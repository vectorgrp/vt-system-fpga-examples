-- Copyright (c) 2026 Vector Informatik GmbH

-- Permission is hereby granted, free of charge, to any person obtaining
-- a copy of this software and associated documentation files (the
-- "Software"), to deal in the Software without restriction, including
-- without limitation the rights to use, copy, modify, merge, publish,
-- distribute, sublicense, and/or sell copies of the Software, and to
-- permit persons to whom the Software is furnished to do so, subject to
-- the following conditions:

-- The above copyright notice and this permission notice shall be
-- included in all copies or substantial portions of the Software.

-- THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
-- EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
-- MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
-- NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
-- LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
-- OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
-- WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

-- eth_cmp_rx_parser.vhd
-- RX path of eth_cmp (Ethernet clock), ported from cmp_gfb_rx_parser. Input is the Rx client stream of
-- eth_mac: the Ethernet payload (CMP message, from byte 14 of the frame, without FCS, including the
-- padding of short frames) with i_valid/i_last/i_error and the frame meta data i_meta. eth_mac has already
-- checked preamble/SFD, FCS and the destination MAC (own MAC or broadcast); this block writes complete
-- records into the RX FIFO.
--   * Accepted frames: EtherType 0x99FE (i_meta.ethertype), CMP version 1, i_last without i_error.
--     Other frames are ignored silently (as in cmp_gfb, the data messages of every frame are staged, but
--     only an accepted frame is published).
--   * MessageType 0x02 (control) with Control Message Payload Type 0x01 (DSR_CTRL_MSG) -> o_dsr after a
--     good frame. Other control messages are ignored.
--   * MessageType 0x04 (transmit data): every data message with SEG = 00, Payload Type 0xFF and
--     VendorId = g_vendor_id becomes a record. No filter on InterfaceId, VendorPayloadType or length.
--   * Trailing bytes shorter than a data message header, or a header with Payload Type 0x00, are padding.
--     A data message whose declared length reaches past the end of the frame makes the frame truncated
--     (o_frame_err).
--   * Records are staged in a ring buffer (2**g_ring_log2 DWORDs, 1024 as in cmp_gfb). A frame is published
--     to the copy engine only after i_last without i_error; otherwise its records are rolled back. A record
--     that does not fit into the ring is dropped together with all following records of the same frame.
--   * The copy engine copies published records into the FIFO, each followed by a commit. A record that
--     does not fit into the FIFO is dropped together with all following records of the same frame.
--     o_msg_dropped pulses once per dropped message.
--   * i_rst (Ethernet reset, asynchronous) resets the parser only (proc_in_frame, proc_parse); records
--     already published are still copied (proc_copy has no reset), so the record framing in the FIFO stays
--     intact. A frame that is running at the reset is not completed: reset eth_mac together with this
--     block, then the next valid byte starts a new frame.
-- Differences to cmp_gfb_rx_parser: no Ethernet header parsing (the byte index starts at the CMP header),
-- no 4-byte delay for the FCS, no MAC filter (eth_mac), EtherType from i_meta, frame end from i_last/i_error,
-- byte counter wide enough for jumbo frames, ring size as generic, payload byte index 12 bit instead of 11 bit
-- (cmp_gfb saturates it at 2047, which corrupts the last bytes of a vendor payload > 2043 bytes; such a
-- message does not fit into the 2047-byte frames of cmp_gfb, but into a jumbo frame).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.eth_cmp_pkg.all;

entity eth_cmp_rx_parser is
    generic (
        g_vendor_id  : std_logic_vector(15 downto 0);
        g_fifo_depth : positive;
        g_ring_log2  : natural := 10      -- staging ring 2**g_ring_log2 DWORDs, >= 10
    );
    port (
        i_clk         : in  std_logic;
        i_rst         : in  std_logic;
        -- Rx client stream of eth_mac
        i_data        : in  t_byte;
        i_valid       : in  std_logic;
        i_last        : in  std_logic;
        i_error       : in  std_logic;
        i_meta        : in  t_eth_meta;
        -- results
        o_dsr         : out std_logic := '0';
        o_fifo_data   : out std_logic_vector(31 downto 0) := (others => '0');
        o_fifo_wr     : out std_logic := '0';
        o_fifo_commit : out std_logic := '0';
        i_fifo_free   : in  unsigned(f_log2c(g_fifo_depth) downto 0);
        o_frame_ok    : out std_logic := '0';
        o_frame_err   : out std_logic := '0';
        o_msg_dropped : out std_logic := '0'
    );
end entity eth_cmp_rx_parser;

architecture rtl of eth_cmp_rx_parser is

    constant c_fw          : natural := f_log2c(g_fifo_depth);
    constant c_rl          : natural := g_ring_log2;
    constant c_ring_words  : natural := 2 ** g_ring_log2;
    constant c_free_margin : natural := 4;    -- FIFO writes not yet visible in i_fifo_free
    constant c_ctrl_type   : natural := c_cmp_hdr_len + 13;  -- Control Message Payload Type
    constant c_dsr_ctrl    : t_byte  := x"01";               -- DSR_CTRL_MSG
    constant c_n_max       : natural := 16383;               -- byte counter saturates here (jumbo frames)

    -- registered input stream
    signal s_we, s_first, s_end, s_good : std_logic := '0';
    signal s_data      : t_byte := (others => '0');
    signal s_et_in     : std_logic := '0';                   -- EtherType of the frame is 0x99FE
    signal s_in_frame  : std_logic := '0';                   -- a byte of the frame was seen, no last yet

    signal s_n         : natural range 0 to c_n_max := 0;    -- payload bytes of the frame so far

    -- frame header
    signal s_et_ok, s_ver_ok : std_logic := '0';
    signal s_mt        : t_byte := (others => '0');
    signal s_ctype     : t_byte := (others => '0');

    -- data message parser
    signal s_phase     : natural range 0 to 2 := 2;          -- 0 header, 1 payload, 2 stop (padding)
    signal s_hpos      : natural range 0 to c_tx_dm_hdr_len - 1 := 0;
    signal s_ts        : std_logic_vector(63 downto 0) := (others => '0');
    signal s_if        : std_logic_vector(31 downto 0) := (others => '0');
    signal s_flags     : t_byte := (others => '0');
    signal s_pt        : t_byte := (others => '0');
    signal s_len_hi    : t_byte := (others => '0');
    signal s_rem       : unsigned(15 downto 0) := (others => '0');
    signal s_pidx      : unsigned(11 downto 0) := (others => '0');  -- byte index in the message payload
    signal s_cand      : std_logic := '0';
    signal s_vpt_hi    : t_byte := (others => '0');
    signal s_vpt       : std_logic_vector(15 downto 0) := (others => '0');
    signal s_plen      : unsigned(10 downto 0) := (others => '0');
    signal s_word      : std_logic_vector(31 downto 0) := (others => '0');
    signal s_widx      : unsigned(9 downto 0) := (others => '0');
    signal s_sdrop     : std_logic := '0';                   -- ring full in this frame: drop the rest

    -- staging ring; bit 32 marks DWORD 3 of the first record of a frame
    type t_stage is array (0 to c_ring_words - 1) of std_logic_vector(32 downto 0);
    signal s_stage     : t_stage;
    signal s_st_we     : std_logic := '0';
    signal s_st_waddr  : unsigned(c_rl - 1 downto 0) := (others => '0');
    signal s_st_wdata  : std_logic_vector(32 downto 0) := (others => '0');
    signal s_raddr     : unsigned(c_rl - 1 downto 0) := (others => '0');
    signal s_st_q      : std_logic_vector(32 downto 0) := (others => '0');

    -- ring pointers (one bit wider than the address: full / empty)
    signal s_st_ptr    : unsigned(c_rl downto 0) := (others => '0');  -- parser: next free word
    signal s_rec_base  : unsigned(c_rl downto 0) := (others => '0');
    signal s_pub       : unsigned(c_rl downto 0) := (others => '0');  -- end of the published frames
    signal s_crd       : unsigned(c_rl downto 0) := (others => '0');  -- copy engine: next record
    signal s_nrec_cur  : natural range 0 to 255 := 0;

    -- record header write queue (after the last payload byte of a record)
    signal s_hq        : natural range 0 to 4 := 0;
    signal s_h_ts      : std_logic_vector(63 downto 0) := (others => '0');
    signal s_h_if      : std_logic_vector(31 downto 0) := (others => '0');
    signal s_h_d3      : std_logic_vector(32 downto 0) := (others => '0');
    signal s_h_base    : unsigned(c_rl - 1 downto 0) := (others => '0');

    signal s_eval      : std_logic := '0';
    signal s_eval_good : std_logic := '0';

    -- copy engine
    type t_cstate is (S_CP_IDLE, S_CP_LEN, S_CP_LEN2, S_CP_LEN3, S_CP_LEN4, S_CP_STREAM, S_CP_FLUSH);
    signal s_cstate    : t_cstate := S_CP_IDLE;
    signal s_cfree     : unsigned(c_fw downto 0) := (others => '0');
    signal s_cdrop     : std_logic := '0';
    signal s_csize     : unsigned(9 downto 0) := (others => '0');
    signal s_ccnt      : unsigned(9 downto 0) := (others => '0');
    signal s_v         : std_logic_vector(0 to 1) := (others => '0');  -- read data valid pipeline
    signal s_l         : std_logic_vector(0 to 1) := (others => '0');  -- last word of the record
    signal s_flush     : natural range 0 to 3 := 0;

    signal s_csof      : std_logic := '0';                              -- record is the first of a frame
    signal s_fsnap     : unsigned(c_fw downto 0) := (others => '0');    -- FIFO free space minus margin
    signal s_drop_s    : std_logic := '0';                              -- pulse: dropped, ring full
    signal s_drop_c    : std_logic := '0';                              -- pulse: dropped, FIFO full
    signal s_drops     : unsigned(7 downto 0) := (others => '0');      -- pending o_msg_dropped pulses

begin

    chk_ring_log2 : assert g_ring_log2 >= 10
        report "eth_cmp_rx_parser: g_ring_log2 must be >= 10" severity failure;

    proc_stage : process(all)
    begin
        if rising_edge(i_clk) then
            if s_st_we = '1' then
                s_stage(to_integer(s_st_waddr)) <= s_st_wdata;
            end if;
            s_st_q <= s_stage(to_integer(s_raddr));
        end if;
    end process proc_stage;

    -- input register: first byte of a frame = first valid byte after i_last (or after the reset)
    proc_in : process(all)
    begin
        if rising_edge(i_clk) then
            s_we    <= i_valid;
            s_first <= i_valid and not s_in_frame;
            s_data  <= i_data;
            s_end   <= i_valid and i_last;
            s_good  <= not i_error;
            if i_meta.ethertype = c_cmp_ethertype then
                s_et_in <= '1';
            else
                s_et_in <= '0';
            end if;
        end if;
    end process proc_in;

    proc_in_frame : process(all)
    begin
        if i_rst = '1' then
            s_in_frame <= '0';
        elsif rising_edge(i_clk) then
            if i_valid = '1' then
                s_in_frame <= not i_last;
            end if;
        end if;
    end process proc_in_frame;

    ---------------------------------------------------------------------------
    -- parser (reset by i_rst)
    ---------------------------------------------------------------------------
    proc_parse : process(all)
        variable v_b    : t_byte;
        variable v_k    : natural range 0 to c_n_max;
        variable v_len  : unsigned(15 downto 0);
        variable v_cand : std_logic;
        variable v_p    : natural range 0 to 4095;
        variable v_lane : natural range 0 to 3;
        variable v_word : std_logic_vector(31 downto 0);
        variable v_pd   : natural range 0 to 512;
        variable v_used : unsigned(c_rl downto 0);
        variable v_vpt  : std_logic_vector(15 downto 0);
    begin
        if i_rst = '1' then
            s_n         <= 0;
            s_phase     <= 2;
            s_hq        <= 0;
            s_eval      <= '0';
            s_mt        <= (others => '0');
            o_dsr       <= '0';
            o_frame_ok  <= '0';
            o_frame_err <= '0';
            s_st_we     <= '0';
            s_drop_s    <= '0';
        elsif rising_edge(i_clk) then
            o_dsr       <= '0';
            o_frame_ok  <= '0';
            o_frame_err <= '0';
            s_st_we     <= '0';
            s_drop_s    <= '0';
            --
            -- record header write queue: DWORD 0..3 of the record just completed
            if s_hq /= 0 then
                s_st_we    <= '1';
                s_st_waddr <= s_h_base + (4 - s_hq);
                case s_hq is
                    when 4      => s_st_wdata <= '0' & s_h_ts(31 downto 0);
                    when 3      => s_st_wdata <= '0' & s_h_ts(63 downto 32);
                    when 2      => s_st_wdata <= '0' & s_h_if;
                    when others => s_st_wdata <= s_h_d3;
                end case;
                s_hq <= s_hq - 1;
            end if;
            --
            if s_we = '1' then
                -- v_k: index of this byte in the CMP message (Ethernet payload)
                if s_first = '1' then
                    v_k        := 0;
                    s_et_ok    <= s_et_in;
                    s_ver_ok   <= '1';
                    s_mt       <= (others => '0');
                    s_ctype    <= (others => '0');
                    s_phase    <= 0;
                    s_hpos     <= 0;
                    s_nrec_cur <= 0;
                    s_sdrop    <= '0';
                    s_st_ptr   <= s_pub;               -- records of an unpublished frame are rolled back
                else
                    v_k := s_n;
                end if;
                if v_k /= c_n_max then
                    s_n <= v_k + 1;
                end if;
                v_b := s_data;
                --
                if v_k = 0 then
                    if v_b /= c_cmp_version then
                        s_ver_ok <= '0';
                    end if;
                elsif v_k = 4 then
                    s_mt <= v_b;
                elsif v_k = c_ctrl_type and s_mt = c_mt_control then
                    s_ctype <= v_b;
                end if;
                --
                if v_k >= c_cmp_hdr_len and s_mt = c_mt_transmit then
                    --
                    if s_phase = 0 then
                        -- Transmit Data Message header
                        case s_hpos is
                            when 0 to 7   => s_ts <= s_ts(55 downto 0) & v_b;
                            when 12 to 15 => s_if <= s_if(23 downto 0) & v_b;
                            when 20       => s_flags <= v_b;
                            when 21       => s_pt <= v_b;
                            when 22       => s_len_hi <= v_b;
                            when others   => null;
                        end case;
                        if s_hpos = c_tx_dm_hdr_len - 1 then
                            v_len := unsigned(std_logic_vector'(s_len_hi & v_b));
                            s_hpos <= 0;
                            if s_pt = x"00" then
                                s_phase <= 2;                       -- INVALID payload type: padding
                            else
                                s_rem      <= v_len;
                                s_pidx     <= (others => '0');
                                s_widx     <= (others => '0');
                                s_word     <= (others => '0');
                                s_rec_base <= s_st_ptr;
                                v_cand := '0';
                                if s_flags(3 downto 2) = "00" and s_pt = c_pt_vendor and v_len >= c_vendor_hdr_len
                                    and v_len <= c_vendor_hdr_len + 2047 then
                                    v_cand := '1';
                                    -- the record must fit into the staging ring
                                    v_pd   := f_rec_payload_dwords(resize(v_len - c_vendor_hdr_len, 11));
                                    v_used := s_st_ptr - s_crd;
                                    if s_sdrop = '1' or to_integer(v_used) + 4 + v_pd > c_ring_words then
                                        v_cand   := '0';
                                        s_sdrop  <= '1';
                                        s_drop_s <= '1';
                                    end if;
                                end if;
                                s_cand <= v_cand;
                                s_plen <= resize(v_len - c_vendor_hdr_len, 11);
                                if v_len /= 0 then
                                    s_phase <= 1;
                                end if;
                            end if;
                        else
                            s_hpos <= s_hpos + 1;
                        end if;
                    --
                    elsif s_phase = 1 then
                        -- payload: VendorId, VendorPayloadType, vendor payload
                        v_cand := s_cand;
                        v_p    := to_integer(s_pidx);
                        v_vpt  := s_vpt_hi & v_b;
                        if v_p = 0 and v_b /= g_vendor_id(15 downto 8) then
                            v_cand := '0';
                        elsif v_p = 1 and v_b /= g_vendor_id(7 downto 0) then
                            v_cand := '0';
                        elsif v_p = 2 then
                            s_vpt_hi <= v_b;
                        elsif v_p = 3 then
                            s_vpt <= v_vpt;
                        elsif v_p >= 4 and v_cand = '1' then
                            v_lane := (v_p - 4) mod 4;
                            v_word := s_word;
                            case v_lane is
                                when 0      => v_word(7 downto 0)   := v_b;
                                when 1      => v_word(15 downto 8)  := v_b;
                                when 2      => v_word(23 downto 16) := v_b;
                                when others => v_word(31 downto 24) := v_b;
                            end case;
                            if v_lane = 3 or s_rem = 1 then
                                s_st_we    <= '1';
                                s_st_waddr <= s_rec_base(c_rl - 1 downto 0) + 4 + s_widx;
                                s_st_wdata <= '0' & v_word;
                                s_widx     <= s_widx + 1;
                                s_word     <= (others => '0');
                            else
                                s_word <= v_word;
                            end if;
                        end if;
                        s_cand <= v_cand;
                        if s_pidx /= 4095 then
                            s_pidx <= s_pidx + 1;
                        end if;
                        s_rem <= s_rem - 1;
                        if s_rem = 1 then
                            -- last byte of the data message
                            s_phase <= 0;
                            if v_cand = '1' then
                                if s_nrec_cur = 0 then
                                    s_h_d3(32) <= '1';               -- first record of the frame
                                else
                                    s_h_d3(32) <= '0';
                                end if;
                                if v_p = 3 then
                                    s_h_d3(31 downto 0) <= v_vpt & f_cmp_to_rec_flags(s_flags) & std_logic_vector(s_plen);
                                else
                                    s_h_d3(31 downto 0) <= s_vpt & f_cmp_to_rec_flags(s_flags) & std_logic_vector(s_plen);
                                end if;
                                s_h_ts     <= s_ts;
                                s_h_if     <= s_if;
                                s_h_base   <= s_rec_base(c_rl - 1 downto 0);
                                s_hq       <= 4;
                                s_st_ptr   <= s_rec_base + 4 + f_rec_payload_dwords(s_plen);
                                if s_nrec_cur /= 255 then
                                    s_nrec_cur <= s_nrec_cur + 1;
                                end if;
                            end if;
                        end if;
                    end if;
                --
                end if;
            end if;
            --
            -- frame end: evaluate once the header write queue is empty
            if s_end = '1' then
                s_eval      <= '1';
                s_eval_good <= s_good;
            end if;
            if s_eval = '1' and s_hq = 0 and s_end = '0' then
                s_eval <= '0';
                if s_et_ok = '1' and s_ver_ok = '1' and s_n >= c_cmp_hdr_len then
                    if s_eval_good = '0' then
                        o_frame_err <= '1';
                    elsif s_mt = c_mt_transmit and s_phase = 1 then
                        o_frame_err <= '1';                         -- data message reaches past the frame end
                    else
                        o_frame_ok <= '1';
                        if s_mt = c_mt_control and s_ctype = c_dsr_ctrl then
                            o_dsr <= '1';
                        elsif s_mt = c_mt_transmit and s_nrec_cur /= 0 then
                            s_pub <= s_st_ptr;                        -- publish the records of this frame
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process proc_parse;

    ---------------------------------------------------------------------------
    -- copy engine: published records -> RX FIFO, in order (not reset by i_rst)
    ---------------------------------------------------------------------------
    proc_copy : process(all)
        variable v_free  : unsigned(c_fw downto 0);
        variable v_cdrop : std_logic;
    begin
        if rising_edge(i_clk) then
            o_fifo_wr     <= '0';
            o_fifo_commit <= '0';
            s_drop_c      <= '0';
            --
            s_v <= '0' & s_v(0);
            s_l <= '0' & s_l(0);
            if s_v(1) = '1' then
                o_fifo_data   <= s_st_q(31 downto 0);
                o_fifo_wr     <= '1';
                o_fifo_commit <= s_l(1);
            end if;
            --
            case s_cstate is
                when S_CP_IDLE =>
                    if s_crd /= s_pub then
                        s_cstate <= S_CP_LEN;
                    end if;
                --
                when S_CP_LEN =>
                    s_raddr  <= s_crd(c_rl - 1 downto 0) + 3;
                    s_cstate <= S_CP_LEN2;
                --
                when S_CP_LEN2 =>
                    s_cstate <= S_CP_LEN3;
                --
                when S_CP_LEN3 =>
                    -- register record size, frame start and a fresh (conservative) FIFO free space (timing)
                    s_csize <= to_unsigned(4 + f_rec_payload_dwords(unsigned(s_st_q(10 downto 0))), 10);
                    s_csof  <= s_st_q(32);
                    if i_fifo_free > c_free_margin then
                        s_fsnap <= i_fifo_free - c_free_margin;
                    else
                        s_fsnap <= (others => '0');
                    end if;
                    s_cstate <= S_CP_LEN4;
                --
                when S_CP_LEN4 =>
                    v_free  := s_cfree;
                    v_cdrop := s_cdrop;
                    if s_csof = '1' then
                        -- first record of a frame: new drop decision, fresh free space
                        v_cdrop := '0';
                        v_free  := s_fsnap;
                    end if;
                    if v_cdrop = '1' or v_free < s_csize then
                        s_drop_c <= '1';
                        s_cdrop  <= '1';
                        s_cfree  <= v_free;
                        s_crd    <= s_crd + s_csize;
                        s_cstate <= S_CP_IDLE;
                    else
                        s_cdrop  <= '0';
                        s_cfree  <= v_free - s_csize;
                        s_ccnt   <= (others => '0');
                        s_cstate <= S_CP_STREAM;
                    end if;
                --
                when S_CP_STREAM =>
                    s_raddr <= s_crd(c_rl - 1 downto 0) + s_ccnt;
                    s_v(0)  <= '1';
                    if s_ccnt = s_csize - 1 then
                        s_l(0)   <= '1';
                        s_flush  <= 2;
                        s_cstate <= S_CP_FLUSH;
                    end if;
                    s_ccnt <= s_ccnt + 1;
                --
                when S_CP_FLUSH =>
                    if s_flush = 0 then
                        s_crd    <= s_crd + s_csize;
                        s_cstate <= S_CP_IDLE;
                    else
                        s_flush <= s_flush - 1;
                    end if;
            end case;
            --
            -- o_msg_dropped: one pulse per dropped message (drop pulses are registered first, timing)
            if s_drops /= 0 then
                o_msg_dropped <= '1';
                s_drops       <= s_drops - 1 + ("" & s_drop_s) + ("" & s_drop_c);
            else
                o_msg_dropped <= '0';
                s_drops       <= s_drops + ("" & s_drop_s) + ("" & s_drop_c);
            end if;
        end if;
    end process proc_copy;

end architecture rtl;
