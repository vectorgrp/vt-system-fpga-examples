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

-- eth_cmp_tx_builder.vhd
-- TX path of eth_cmp (Ethernet clock), ported from cmp_gfb_tx_builder: reads records from the TX FIFO and
-- builds CMP messages (the Ethernet payload: one CMP header and one Captured Data Message (Vendor, Payload
-- Type 0xFF) per record) into a frame buffer, which eth_cmp_tx_adapter reads and hands to eth_mac. The
-- Ethernet header (destination/source MAC, EtherType), padding and FCS are added by eth_mac.
--   * A record is processed only when it is complete in the FIFO (headers read, then wait for the payload).
--   * PayloadLength > g_max_frame - 28 (1472 at the default): record is read and discarded (o_rec_oversize).
--   * i_allowed = '0': records are read and discarded, an accumulated frame is discarded
--     (o_rec_dropped once per record). A frame already handed to the transmitter is never cut.
--   * Accumulation off: one record per frame. On: records are collected until the next record does not
--     fit under i_max_frame_bytes (clamped 64..g_max_frame, Ethernet payload = CMP header + data messages),
--     i_acc_timeout_us (0 -> 1000) expired since the first record, or the accumulation is switched off.
--     A record is never split; a single record larger than the limit goes out alone.
--   * Sequence counter +1 per frame in wire order, 0 after reset.
-- Double buffer: the frame buffer has two banks of 2 KB (bank = address bit 11). The builder fills one
-- bank while the transmitter sends the other one, so building and sending run in parallel. A closed
-- frame waits in its bank (ready) until the transmitter is idle; banks are sent in the order they were
-- closed. The sequence number is assigned when a bank is handed to the transmitter (o_frame_sent), and
-- the read path inserts it into CMP header bytes 6/7, so a ready frame that is discarded uses no number.
-- i_allowed = '0' also discards a ready frame that was not handed over yet (o_rec_dropped per record).
-- i_rst (Ethernet reset) resets the sequence counter and discards the open and the ready frame, but never
-- breaks the record framing in the FIFO: a record that is being read is read to its end. A frame that is
-- just being closed when a short reset comes may still be sent (with sequence 0). For this reason i_rst is
-- evaluated synchronously in proc_build and is not an asynchronous reset of the process: the state machine
-- keeps running while i_rst = '1'.
-- Differences to cmp_gfb_tx_builder: the buffer holds the CMP message only (no 14-byte Ethernet header,
-- o_len = Ethernet payload length), frame limit g_max_frame instead of the constant 1500.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.eth_cmp_pkg.all;

entity eth_cmp_tx_builder is
    generic (
        g_device_id  : std_logic_vector(15 downto 0);
        g_stream_id  : t_byte;
        g_vendor_id  : std_logic_vector(15 downto 0);
        g_fifo_depth : positive;
        g_max_frame  : positive := c_eth_max_payload   -- largest Ethernet payload of a frame, 64 .. 1500
    );
    port (
        i_clk             : in  std_logic;
        i_rst             : in  std_logic;
        -- TX FIFO read side (show-ahead)
        i_fifo_q          : in  std_logic_vector(31 downto 0);
        i_fifo_empty      : in  std_logic;
        o_fifo_rd         : out std_logic;
        i_fifo_used       : in  unsigned(f_log2c(g_fifo_depth) downto 0);
        i_fifo_clr        : in  std_logic;
        -- configuration (Ethernet clock domain)
        i_allowed         : in  std_logic;
        i_acc_enable      : in  std_logic;
        i_acc_timeout_us  : in  unsigned(31 downto 0);
        i_max_frame_bytes : in  unsigned(10 downto 0);
        -- transmitter (eth_cmp_tx_adapter)
        o_req             : out std_logic := '0';
        o_len             : out std_logic_vector(10 downto 0) := (others => '0');
        i_addr            : in  std_logic_vector(10 downto 0);
        o_q               : out t_byte;
        i_busy            : in  std_logic;
        -- status pulses
        o_frame_sent      : out std_logic := '0';
        o_rec_dropped     : out std_logic := '0';
        o_rec_oversize    : out std_logic := '0'
    );
end entity eth_cmp_tx_builder;

architecture rtl of eth_cmp_tx_builder is

    constant c_dm_start : natural := c_cmp_hdr_len;                    -- 8: first data message
    constant c_dm_hdr   : natural := c_cap_dm_hdr_len + c_vendor_hdr_len; -- 20 bytes before the payload
    constant c_max_rec  : natural := g_max_frame - c_cmp_hdr_len - c_dm_hdr;  -- largest record payload

    type t_state is (S_IDLE, S_HDR, S_WAITREC, S_DECIDE, S_DMH, S_PAY, S_RECDONE, S_SKIP, S_DROPFRAME,
                     S_CLOSE, S_READY, S_DROPREADY);
    signal s_state      : t_state := S_IDLE;

    -- frame buffer: two banks, bank = address bit 11
    type t_ram is array (0 to 4095) of t_byte;
    signal s_ram        : t_ram;
    signal s_we         : std_logic := '0';
    signal s_waddr      : unsigned(11 downto 0) := (others => '0');
    signal s_wdata      : t_byte := (others => '0');
    signal s_ram_q      : t_byte := (others => '0');
    signal s_rsel       : natural range 0 to 2 := 0;   -- 1/2: read address is sequence byte 6/7

    -- banks: free (empty or being filled), ready (closed, waits for the transmitter), send (on the wire)
    type t_bank_st is (S_BANK_FREE, S_BANK_READY, S_BANK_SEND);
    type t_bank_st_array is array (0 to 1) of t_bank_st;
    type t_len_array is array (0 to 1) of unsigned(10 downto 0);
    type t_recs_array is array (0 to 1) of natural range 0 to 127;
    signal s_bst        : t_bank_st_array := (others => S_BANK_FREE);
    signal s_blen       : t_len_array := (others => (others => '0'));
    signal s_brecs      : t_recs_array := (others => 0);
    signal s_fb         : natural range 0 to 1 := 0;    -- bank being filled
    signal s_nb         : natural range 0 to 1 := 0;    -- next bank to send (banks alternate)
    signal s_sb         : natural range 0 to 1 := 0;    -- bank the transmitter reads
    signal s_guard      : natural range 0 to 3 := 0;    -- cycles until i_busy reflects a request
    signal s_tx_seq     : unsigned(15 downto 0) := (others => '0');
    signal s_fill_free  : boolean;

    -- current record
    signal s_ts         : std_logic_vector(63 downto 0) := (others => '0');
    signal s_if         : std_logic_vector(31 downto 0) := (others => '0');
    signal s_d3         : std_logic_vector(31 downto 0) := (others => '0');
    signal s_hidx       : natural range 0 to 3 := 0;
    signal s_pd         : natural range 0 to 512 := 0;      -- payload DWORDs
    signal s_rem        : natural range 0 to 2047 := 0;     -- payload bytes left
    signal s_lane       : natural range 0 to 3 := 0;
    signal s_skip_cnt   : natural range 0 to 512 := 0;      -- DWORDs left to discard
    signal s_oversize   : std_logic := '0';
    signal s_k          : natural range 0 to 31 := 0;
    signal s_pending    : std_logic := '0';                 -- record headers read, frame closed first
    signal s_rst_pend   : std_logic := '0';                 -- Ethernet reset seen: drop the open frame

    -- current frame
    signal s_open       : std_logic := '0';
    signal s_pos        : unsigned(10 downto 0) := to_unsigned(c_dm_start, 11);
    signal s_rec_start  : unsigned(10 downto 0) := to_unsigned(c_dm_start, 11);
    signal s_recs       : natural range 0 to 127 := 0;
    signal s_seq        : unsigned(15 downto 0) := (others => '0');
    signal s_acc_left   : unsigned(31 downto 0) := (others => '0');
    signal s_div        : natural range 0 to c_eth_cycles_per_us - 1 := 0;
    signal s_maxb       : unsigned(10 downto 0) := to_unsigned(g_max_frame, 11);

    signal s_rd         : std_logic;
    signal s_len        : unsigned(10 downto 0);

    -- byte k of the Captured Data Message header incl. VendorId/VendorPayloadType (20 bytes)
    function f_dm_hdr_byte(k : natural; ts : std_logic_vector(63 downto 0); ifid, d3 : std_logic_vector(31 downto 0);
                           vid : std_logic_vector(15 downto 0)) return t_byte is
        variable v_l : unsigned(15 downto 0);
        variable v_h : t_byte_array(0 to c_dm_hdr - 1);
    begin
        v_l := resize(unsigned(d3(10 downto 0)), 16) + c_vendor_hdr_len;
        ts_loop : for i in 0 to 7 loop
            v_h(i) := ts(63 - 8 * i downto 56 - 8 * i);
        end loop ts_loop;
        if_loop : for i in 0 to 3 loop
            v_h(8 + i) := ifid(31 - 8 * i downto 24 - 8 * i);
        end loop if_loop;
        v_h(12) := f_rec_flags_to_cmp(d3(15 downto 11));
        v_h(13) := c_pt_vendor;
        v_h(14) := std_logic_vector(v_l(15 downto 8));
        v_h(15) := std_logic_vector(v_l(7 downto 0));
        v_h(16) := vid(15 downto 8);
        v_h(17) := vid(7 downto 0);
        v_h(18) := d3(31 downto 24);
        v_h(19) := d3(23 downto 16);
        return v_h(k);
    end function f_dm_hdr_byte;

    -- byte k of the CMP header (8 bytes)
    function f_cmp_hdr_byte(k : natural; seq : unsigned(15 downto 0)) return t_byte is
        variable v_h : t_byte_array(0 to c_dm_start - 1);
    begin
        v_h(0) := c_cmp_version;
        v_h(1) := x"00";
        v_h(2) := g_device_id(15 downto 8);
        v_h(3) := g_device_id(7 downto 0);
        v_h(4) := c_mt_data;
        v_h(5) := g_stream_id;
        v_h(6) := std_logic_vector(seq(15 downto 8));
        v_h(7) := std_logic_vector(seq(7 downto 0));
        return v_h(k);
    end function f_cmp_hdr_byte;

begin

    chk_max_frame : assert g_max_frame >= 64 and g_max_frame <= c_eth_max_payload
        report "eth_cmp_tx_builder: g_max_frame must be 64 .. 1500" severity failure;

    -- FIFO read strobe (show-ahead: the word at i_fifo_q is taken at this edge)
    asg_rd : s_rd <= '1' when i_fifo_empty = '0' and i_fifo_clr = '0' and
                              ((s_state = S_HDR) or
                               (s_state = S_PAY and (s_lane = 3 or s_rem = 1)) or
                               (s_state = S_SKIP and s_skip_cnt /= 0)) else '0';
    asg_fifo_rd : o_fifo_rd <= s_rd;

    asg_len : s_len <= unsigned(s_d3(10 downto 0));

    asg_fill_free : s_fill_free <= s_bst(s_fb) = S_BANK_FREE;

    -- frame buffer: write port from the builder, read port for the transmitter (1 cycle latency); the
    -- sequence number of the frame on the wire replaces CMP header bytes 6/7
    proc_ram : process(all)
    begin
        if rising_edge(i_clk) then
            if s_we = '1' then
                s_ram(to_integer(s_waddr)) <= s_wdata;
            end if;
            s_ram_q <= s_ram(s_sb * 2048 + to_integer(unsigned(i_addr)));
            if unsigned(i_addr) = 6 then
                s_rsel <= 1;
            elsif unsigned(i_addr) = 7 then
                s_rsel <= 2;
            else
                s_rsel <= 0;
            end if;
        end if;
    end process proc_ram;

    asg_q : o_q <= std_logic_vector(s_tx_seq(15 downto 8)) when s_rsel = 1 else
                   std_logic_vector(s_tx_seq(7 downto 0)) when s_rsel = 2 else
                   s_ram_q;

    proc_build : process(all)
        variable v_len  : natural range 0 to 2047;
        variable v_dm   : natural range 0 to 4095;
    begin
        if rising_edge(i_clk) then
            s_we           <= '0';
            o_req          <= '0';
            o_frame_sent   <= '0';
            o_rec_dropped  <= '0';
            o_rec_oversize <= '0';
            --
            -- configuration: frame size limit
            if i_max_frame_bytes < 64 then
                s_maxb <= to_unsigned(64, 11);
            elsif i_max_frame_bytes > g_max_frame then
                s_maxb <= to_unsigned(g_max_frame, 11);
            else
                s_maxb <= i_max_frame_bytes;
            end if;
            --
            -- accumulation timer (microseconds since the first record of the open frame)
            if s_open = '1' then
                if s_div = c_eth_cycles_per_us - 1 then
                    s_div <= 0;
                    if s_acc_left /= 0 then
                        s_acc_left <= s_acc_left - 1;
                    end if;
                else
                    s_div <= s_div + 1;
                end if;
            end if;
            --
            if i_rst = '1' then
                s_rst_pend <= '1';
            end if;
            --
            case s_state is
                --
                when S_IDLE =>
                    if s_rst_pend = '1' then
                        -- the open frame is discarded (the ready frame was discarded at i_rst, see below)
                        s_rst_pend <= '0';
                        s_open     <= '0';
                        s_pos      <= to_unsigned(c_dm_start, 11);
                        s_recs     <= 0;
                    elsif i_allowed = '0' and s_bst(s_nb) = S_BANK_READY then
                        s_state <= S_DROPREADY;
                    elsif s_open = '1' and i_allowed = '0' then
                        s_state <= S_DROPFRAME;
                    elsif s_open = '1' and (i_acc_enable = '0' or s_acc_left = 0) then
                        s_k     <= 0;
                        s_state <= S_CLOSE;
                    elsif i_fifo_clr = '0' and i_fifo_empty = '0' and i_fifo_used >= 4 and
                          (s_fill_free or i_allowed = '0') then
                        s_hidx  <= 0;
                        s_state <= S_HDR;
                    end if;
                --
                when S_HDR =>
                    if i_fifo_clr = '1' then
                        s_state <= S_IDLE;
                    elsif i_fifo_empty = '0' then
                        case s_hidx is
                            when 0      => s_ts(31 downto 0)  <= i_fifo_q;
                            when 1      => s_ts(63 downto 32) <= i_fifo_q;
                            when 2      => s_if <= i_fifo_q;
                            when others => s_d3 <= i_fifo_q;
                        end case;
                        if s_hidx = 3 then
                            s_pd    <= f_rec_payload_dwords(unsigned(i_fifo_q(10 downto 0)));
                            s_state <= S_WAITREC;
                        else
                            s_hidx <= s_hidx + 1;
                        end if;
                    end if;
                --
                when S_WAITREC =>
                    if i_fifo_clr = '1' then
                        s_state <= S_IDLE;
                    elsif i_fifo_used >= s_pd then
                        s_state <= S_DECIDE;
                    end if;
                --
                when S_DECIDE =>
                    v_len := to_integer(s_len);
                    v_dm  := c_dm_hdr + v_len;
                    s_rem <= v_len;
                    if v_len > c_max_rec then
                        s_oversize <= '1';
                        s_skip_cnt <= s_pd;
                        s_state    <= S_SKIP;
                    elsif i_allowed = '0' then
                        s_oversize <= '0';
                        s_skip_cnt <= s_pd;
                        s_state    <= S_SKIP;
                    elsif s_fill_free then
                        if s_open = '1' and to_integer(s_pos) + v_dm > to_integer(s_maxb) then
                            -- does not fit: send the open frame first, then come back with this record
                            s_pending <= '1';
                            s_k       <= 0;
                            s_state   <= S_CLOSE;
                        else
                            if s_open = '0' then
                                s_open     <= '1';
                                s_recs     <= 0;
                                s_div      <= 0;
                                if i_acc_timeout_us = 0 then
                                    s_acc_left <= to_unsigned(1000, 32);
                                else
                                    s_acc_left <= i_acc_timeout_us;
                                end if;
                            end if;
                            s_rec_start <= s_pos;
                            s_k         <= 0;
                            s_state     <= S_DMH;
                        end if;
                    end if;
                --
                when S_DMH =>
                    s_we    <= '1';
                    s_waddr <= to_unsigned(s_fb, 1) & s_pos;
                    s_wdata <= f_dm_hdr_byte(s_k, s_ts, s_if, s_d3, g_vendor_id);
                    s_pos   <= s_pos + 1;
                    if s_k = c_dm_hdr - 1 then
                        s_lane <= 0;
                        if s_rem = 0 then
                            s_state <= S_RECDONE;
                        else
                            s_state <= S_PAY;
                        end if;
                    else
                        s_k <= s_k + 1;
                    end if;
                --
                when S_PAY =>
                    if i_fifo_clr = '1' then
                        -- producer side was reset: drop the partially written record
                        s_pos <= s_rec_start;
                        if s_recs = 0 then
                            s_open <= '0';
                        end if;
                        s_state <= S_IDLE;
                    elsif i_fifo_empty = '0' then
                        s_we    <= '1';
                        s_waddr <= to_unsigned(s_fb, 1) & s_pos;
                        s_wdata <= f_lane_byte(i_fifo_q, s_lane);
                        s_pos   <= s_pos + 1;
                        s_rem   <= s_rem - 1;
                        if s_lane = 3 or s_rem = 1 then
                            s_lane <= 0;
                        else
                            s_lane <= s_lane + 1;
                        end if;
                        if s_rem = 1 then
                            s_state <= S_RECDONE;
                        end if;
                    end if;
                --
                when S_RECDONE =>
                    s_recs <= s_recs + 1;
                    if i_acc_enable = '0' then
                        s_k     <= 0;
                        s_state <= S_CLOSE;
                    else
                        s_state <= S_IDLE;
                    end if;
                --
                when S_SKIP =>
                    if i_fifo_clr = '1' then
                        s_state <= S_IDLE;
                    elsif s_skip_cnt = 0 then
                        o_rec_oversize <= s_oversize;
                        o_rec_dropped  <= not s_oversize;
                        s_state        <= S_IDLE;
                    elsif i_fifo_empty = '0' then
                        s_skip_cnt <= s_skip_cnt - 1;
                    end if;
                --
                when S_DROPFRAME =>
                    if s_recs = 0 then
                        s_open  <= '0';
                        s_pos   <= to_unsigned(c_dm_start, 11);
                        s_state <= S_IDLE;
                    else
                        o_rec_dropped <= '1';
                        s_recs        <= s_recs - 1;
                    end if;
                --
                when S_CLOSE =>
                    -- sequence bytes 6/7 are written as 0; the read path inserts the number at hand-over
                    s_we    <= '1';
                    s_waddr <= to_unsigned(s_fb, 1) & to_unsigned(s_k, 11);
                    s_wdata <= f_cmp_hdr_byte(s_k, (others => '0'));
                    if s_k = c_dm_start - 1 then
                        s_state <= S_READY;
                    else
                        s_k <= s_k + 1;
                    end if;
                --
                when S_READY =>
                    s_bst(s_fb)   <= S_BANK_READY;
                    s_blen(s_fb)  <= s_pos;
                    s_brecs(s_fb) <= s_recs;
                    s_fb          <= 1 - s_fb;
                    s_k           <= 0;
                    s_open        <= '0';
                    s_recs        <= 0;
                    s_pos         <= to_unsigned(c_dm_start, 11);
                    if s_pending = '1' then
                        s_pending <= '0';
                        s_state   <= S_DECIDE;
                    else
                        s_state <= S_IDLE;
                    end if;
                --
                when S_DROPREADY =>
                    -- Data Sink Ready lost: the ready frame is not sent, each of its records counts as dropped.
                    -- The sender waits until the drop is complete; an Ethernet reset frees the bank and ends it.
                    -- Invariant: at most one bank is READY here (a READY bank is handed over in the next cycle
                    -- while sending is allowed), so the next bank to send is the one being filled (s_fb).
                    if s_bst(s_nb) /= S_BANK_READY then
                        s_state <= S_IDLE;
                    elsif s_brecs(s_nb) = 0 then
                        s_bst(s_nb) <= S_BANK_FREE;
                        s_nb        <= s_fb;
                        s_state     <= S_IDLE;
                    else
                        o_rec_dropped <= '1';
                        s_brecs(s_nb) <= s_brecs(s_nb) - 1;
                    end if;
            --
            end case;
            --
            -- sender: hands the next ready bank to the transmitter and frees the bank after the frame
            if s_guard /= 0 then
                s_guard <= s_guard - 1;
            elsif s_bst(s_sb) = S_BANK_SEND and i_busy = '0' then
                s_bst(s_sb) <= S_BANK_FREE;
            elsif s_bst(s_sb) /= S_BANK_SEND and s_bst(s_nb) = S_BANK_READY and i_busy = '0' and i_allowed = '1' and
                  i_rst = '0' and s_state /= S_DROPREADY then
                o_req        <= '1';
                o_len        <= std_logic_vector(s_blen(s_nb));
                o_frame_sent <= '1';
                s_tx_seq     <= s_seq;
                s_seq        <= s_seq + 1;
                s_bst(s_nb)  <= S_BANK_SEND;
                s_sb         <= s_nb;
                s_nb         <= 1 - s_nb;
                s_guard      <= 2;
            end if;
            --
            -- Ethernet reset: sequence 0. A ready bank is freed at once. A bank on the wire is freed by the
            -- sender after the frame. The bank being filled is dropped in S_IDLE (s_rst_pend). The next bank to
            -- send is the one being filled.
            if i_rst = '1' then
                s_seq <= (others => '0');
                banks : for b in 0 to 1 loop
                    if s_bst(b) = S_BANK_READY then
                        s_bst(b) <= S_BANK_FREE;
                    end if;
                end loop banks;
                s_nb <= s_fb;
            end if;
        end if;
    end process proc_build;

end architecture rtl;
