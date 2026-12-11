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

-- eth_mac.vhd
-- Ethernet MAC layer (GMII, 1 byte per clock in the Ethernet clock, 125 MHz). Interfaces: README.md, section 'Interfaces between the layers'.
--   * Receive: detect preamble/SFD, check FCS, MAC filter (own MAC or broadcast,
--     all frames with g_promiscuous = true). The payload area is output (from byte 14,
--     without FCS, including padding) as byte stream o_rx_data/o_rx_valid/o_rx_last/o_rx_error.
--     To do this the MAC holds back the last 4 bytes (FCS) and one further byte, so that o_rx_last
--     is on the last payload byte. o_rx_error is valid only with o_rx_last (FCS wrong,
--     i_rx_er during the frame, frame longer than g_mtu + 18 bytes). o_rx_meta (destination MAC,
--     source MAC, EtherType) is stable from the first valid byte to o_rx_last.
--     Frames that do not pass the MAC filter, and frames without a payload byte (at most
--     header + FCS = 18 bytes) are not output. No ready: the sink must keep up.
--     o_rx_frame_ok / o_rx_frame_err: one pulse per frame after the SFD, independent of the MAC filter
--     (as before in the former udp_ki_rx); err on FCS error, i_rx_er, oversize or too short a frame.
--   * Transmit: send job i_tx_req_valid/o_tx_req_ready with i_tx_req_meta (destination MAC, EtherType) and
--     i_tx_req_len (payload bytes, 1 .. g_mtu). Send jobs with length 0 or > g_mtu are rejected with a
--     pulse on o_tx_req_reject (in the clock after the handshake), nothing is sent.
--     Then the MAC sends preamble/SFD and header (source MAC = o_my_mac) and then pulls the
--     payload with o_tx_ready. Below 46 payload bytes it is padded with zeros (frame without FCS
--     at least 60 bytes), then FCS and at least 12 bytes inter-frame gap (IFG) follow.
--     Contract: From the first o_tx_ready the source must supply a byte (i_tx_valid = '1') in every clock
--     with o_tx_ready = '1'; i_tx_last exactly on the i_tx_req_len-th byte.
--     If a byte is missing (underrun) or i_tx_last does not match the length, the MAC aborts the frame:
--     the current byte goes out with o_tx_er = '1', then immediately a deliberately wrong FCS
--     (non-inverted CRC) and the IFG. o_tx_underrun outputs a pulse, o_tx_frame does not.
--     The source must discard the rest of the packet.
--     i_tx_valid must not depend on o_tx_ready (o_tx_ready is combinatorial).
--   * i_rx_clk_en / i_tx_clk_en (as in the former udp_ki_rx/udp_ki_tx): Receive evaluates only clocks with
--     i_rx_clk_en = '1', the transmit path outputs a new GMII byte only in clocks with i_tx_clk_en = '1'.
--     o_tx_ready is therefore set only in clocks with i_tx_clk_en = '1'; with
--     a permanent '1' (1000 Mbit/s) the MAC pulls one byte per clock. If i_tx_clk_en is temporarily '0',
--     the source simply waits (o_tx_ready = '0' is not a gap in the sense of the contract).
--     o_rx_valid is a pulse per received byte (in clocks with i_rx_clk_en = '1').
--   * MAC: the MAC of the base (i_mac_valid/i_mac_value; only if valid, /= 0 and not multicast),
--     otherwise g_my_mac; the MAC used is at o_my_mac (Ethernet clock). The base MAC is read in as before
--     in the former udp_ki_top via a register s_cdc_mac_meta (quasi-static signal).
-- One clock (i_clk), asynchronous reset i_rst. The reset must already be synchronized to i_clk.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_mac is
    generic (
        g_my_mac      : std_logic_vector(47 downto 0) := x"025658380001";  -- if the base does not supply a valid MAC
        g_mtu         : positive                      := c_default_mtu;    -- maximum payload bytes per frame (>= 46)
        g_promiscuous : boolean                       := false             -- true: output all frames
    );
    port (
        i_clk           : in  std_logic;
        i_rst           : in  std_logic;
        -- own MAC
        i_mac_valid     : in  std_logic;
        i_mac_value     : in  std_logic_vector(47 downto 0);
        o_my_mac        : out std_logic_vector(47 downto 0);
        -- GMII RX
        i_rx_clk_en     : in  std_logic;
        i_rx_dv         : in  std_logic;
        i_rx_er         : in  std_logic;
        i_rx_data       : in  t_byte;
        -- GMII TX
        i_tx_clk_en     : in  std_logic;
        o_tx_en         : out std_logic := '0';
        o_tx_er         : out std_logic := '0';
        o_tx_data       : out t_byte    := (others => '0');
        -- Rx client (payload area of the frame)
        o_rx_data       : out t_byte     := (others => '0');
        o_rx_valid      : out std_logic  := '0';
        o_rx_last       : out std_logic  := '0';
        o_rx_error      : out std_logic  := '0';
        o_rx_meta       : out t_eth_meta := (dst_mac => (others => '0'), src_mac => (others => '0'),
                                             ethertype => (others => '0'));
        -- Tx client: send job
        i_tx_req_valid  : in  std_logic;
        o_tx_req_ready  : out std_logic;
        i_tx_req_meta   : in  t_eth_tx_meta;
        i_tx_req_len    : in  std_logic_vector(15 downto 0);
        -- Tx client: data
        i_tx_data       : in  t_byte;
        i_tx_valid      : in  std_logic;
        i_tx_last       : in  std_logic;
        o_tx_ready      : out std_logic;
        -- Events (1-clock pulses, e.g. for LEDs and counters)
        o_rx_frame_ok   : out std_logic := '0';
        o_rx_frame_err  : out std_logic := '0';
        o_tx_frame      : out std_logic := '0';
        o_tx_underrun   : out std_logic := '0';
        o_tx_req_reject : out std_logic := '0'
    );
end entity eth_mac;

architecture rtl of eth_mac is

    constant c_hdr_len     : natural := 14;           -- destination MAC, source MAC, EtherType
    constant c_fcs_len     : natural := 4;
    constant c_min_payload : natural := 46;           -- frame without FCS at least 60 bytes
    constant c_max_frame   : natural := g_mtu + 18;   -- header + payload bytes + FCS
    constant c_broadcast   : std_logic_vector(47 downto 0) := x"FFFFFFFFFFFF";

    -- own MAC
    signal s_cdc_mac_meta : std_logic_vector(48 downto 0) := (others => '0');
    signal s_my_mac       : std_logic_vector(47 downto 0) := g_my_mac;

    -- Receive
    type t_rx_state is (S_RX_IDLE, S_RX_PRE, S_RX_FRAME, S_RX_DROP);
    signal s_rx_state  : t_rx_state                    := S_RX_IDLE;
    signal s_rx_cnt    : natural range 0 to c_max_frame := 0;           -- byte index in the frame (from destination MAC)
    signal s_rx_sr     : std_logic_vector(31 downto 0) := (others => '0');  -- last 4 bytes (FCS)
    signal s_rx_crc    : std_logic_vector(31 downto 0) := (others => '1');
    signal s_rx_err    : std_logic                     := '0';          -- i_rx_er in the frame
    signal s_rx_ovf    : std_logic                     := '0';          -- frame longer than c_max_frame
    signal s_rx_pass   : std_logic                     := '0';          -- MAC filter passed
    signal s_rx_dst    : std_logic_vector(47 downto 0) := (others => '0');
    signal s_rx_src    : std_logic_vector(47 downto 0) := (others => '0');
    signal s_rx_type   : std_logic_vector(15 downto 0) := (others => '0');
    signal s_rx_pend   : t_byte                        := (others => '0');  -- held-back payload byte
    signal s_rx_pend_v : std_logic                     := '0';

    -- Transmit
    type t_tx_state is (S_TX_IDLE, S_TX_PRE, S_TX_HEADER, S_TX_DATA, S_TX_PAD, S_TX_FCS, S_TX_IFG);
    signal s_tx_state  : t_tx_state                        := S_TX_IDLE;
    signal s_tx_hdr    : t_byte_array(0 to c_hdr_len - 1)  := (others => (others => '0'));
    signal s_tx_last_i : natural range 0 to g_mtu - 1      := 0;        -- index of the last payload byte
    signal s_tx_p      : natural range 0 to g_mtu + c_min_payload := 0; -- index of the payload byte
    signal s_tx_k      : natural range 0 to 15             := 0;
    signal s_tx_crc    : std_logic_vector(31 downto 0)     := (others => '1');
    signal s_tx_bad    : std_logic                         := '0';      -- frame aborted

begin

    ---------------------------------------------------------------------------
    -- Own MAC: base MAC (valid, not 0, not multicast; the base reports 0
    -- as valid), otherwise g_my_mac
    ---------------------------------------------------------------------------
    proc_mac_sel : process(all)
    begin
        if rising_edge(i_clk) then
            s_cdc_mac_meta <= i_mac_valid & i_mac_value;
            if s_cdc_mac_meta(48) = '1' and s_cdc_mac_meta(47 downto 0) /= x"000000000000"
               and s_cdc_mac_meta(40) = '0' then
                s_my_mac <= s_cdc_mac_meta(47 downto 0);
            else
                s_my_mac <= g_my_mac;
            end if;
        end if;
    end process proc_mac_sel;

    asg_my_mac : o_my_mac <= s_my_mac;

    ---------------------------------------------------------------------------
    -- Receive
    ---------------------------------------------------------------------------
    proc_rx : process(all)
        variable v_fcs_ok : boolean;
        variable v_good   : boolean;
    begin
        if i_rst = '1' then
            s_rx_state     <= S_RX_IDLE;
            s_rx_pend_v    <= '0';
            s_rx_pass      <= '0';
            o_rx_valid     <= '0';
            o_rx_last      <= '0';
            o_rx_error     <= '0';
            o_rx_frame_ok  <= '0';
            o_rx_frame_err <= '0';
        elsif rising_edge(i_clk) then
            o_rx_valid     <= '0';
            o_rx_last      <= '0';
            o_rx_error     <= '0';
            o_rx_frame_ok  <= '0';
            o_rx_frame_err <= '0';
            --
            case s_rx_state is
                --
                when S_RX_IDLE =>
                    if i_rx_clk_en = '1' and i_rx_dv = '1' then
                        if i_rx_data = x"55" then
                            s_rx_state <= S_RX_PRE;
                        else
                            s_rx_state <= S_RX_DROP;
                        end if;
                    end if;
                --
                when S_RX_PRE =>
                    if i_rx_clk_en = '1' then
                        if i_rx_dv = '0' then
                            s_rx_state <= S_RX_IDLE;
                        elsif i_rx_data = x"D5" then
                            s_rx_state  <= S_RX_FRAME;
                            s_rx_cnt    <= 0;
                            s_rx_crc    <= (others => '1');
                            s_rx_err    <= '0';
                            s_rx_ovf    <= '0';
                            s_rx_pass   <= '0';
                            s_rx_pend_v <= '0';
                        elsif i_rx_data /= x"55" then
                            s_rx_state <= S_RX_DROP;
                        end if;
                    end if;
                --
                when S_RX_DROP =>
                    if i_rx_clk_en = '1' and i_rx_dv = '0' then
                        s_rx_state <= S_RX_IDLE;
                    end if;
                --
                when S_RX_FRAME =>
                    if i_rx_clk_en = '1' then
                        if i_rx_dv = '1' then
                            if i_rx_er = '1' then
                                s_rx_err <= '1';
                            end if;
                            --
                            if s_rx_ovf = '0' then
                                if s_rx_cnt = c_max_frame then
                                    -- too long: ignore the rest, error with last
                                    s_rx_ovf <= '1';
                                else
                                    -- header
                                    if s_rx_cnt < 6 then
                                        s_rx_dst <= s_rx_dst(39 downto 0) & i_rx_data;
                                    elsif s_rx_cnt < 12 then
                                        s_rx_src <= s_rx_src(39 downto 0) & i_rx_data;
                                    elsif s_rx_cnt < c_hdr_len then
                                        s_rx_type <= s_rx_type(7 downto 0) & i_rx_data;
                                    end if;
                                    --
                                    -- header complete: meta data and MAC filter
                                    if s_rx_cnt = c_hdr_len then
                                        o_rx_meta.dst_mac   <= s_rx_dst;
                                        o_rx_meta.src_mac   <= s_rx_src;
                                        o_rx_meta.ethertype <= s_rx_type;
                                        if g_promiscuous or s_rx_dst = s_my_mac or s_rx_dst = c_broadcast then
                                            s_rx_pass <= '1';
                                        end if;
                                    end if;
                                    --
                                    -- CRC runs 4 bytes behind, so that the FCS is excluded at the end
                                    s_rx_sr <= s_rx_sr(23 downto 0) & i_rx_data;
                                    if s_rx_cnt >= c_fcs_len then
                                        s_rx_crc <= f_crc32_byte(s_rx_crc, s_rx_sr(31 downto 24));
                                    end if;
                                    --
                                    -- payload byte s_rx_cnt - 4 is certainly not FCS: it is held back,
                                    -- the previously held-back byte goes out
                                    if s_rx_cnt >= c_hdr_len + c_fcs_len and s_rx_pass = '1' then
                                        if s_rx_pend_v = '1' then
                                            o_rx_data  <= s_rx_pend;
                                            o_rx_valid <= '1';
                                        end if;
                                        s_rx_pend   <= s_rx_sr(31 downto 24);
                                        s_rx_pend_v <= '1';
                                    end if;
                                    --
                                    s_rx_cnt <= s_rx_cnt + 1;
                                end if;
                            end if;
                        else
                            -- frame end: check FCS, output held-back byte with last
                            v_fcs_ok := (not s_rx_crc) = (s_rx_sr(7 downto 0) & s_rx_sr(15 downto 8)
                                                         & s_rx_sr(23 downto 16) & s_rx_sr(31 downto 24));
                            v_good   := v_fcs_ok and s_rx_err = '0' and s_rx_ovf = '0'
                                        and s_rx_cnt > c_hdr_len + c_fcs_len;
                            if v_good then
                                o_rx_frame_ok <= '1';
                            else
                                o_rx_frame_err <= '1';
                            end if;
                            if s_rx_pend_v = '1' then
                                o_rx_data  <= s_rx_pend;
                                o_rx_valid <= '1';
                                o_rx_last  <= '1';
                                if not v_good then
                                    o_rx_error <= '1';
                                end if;
                            end if;
                            s_rx_pend_v <= '0';
                            s_rx_state  <= S_RX_IDLE;
                        end if;
                    end if;
            --
            end case;
        end if;
    end process proc_rx;

    ---------------------------------------------------------------------------
    -- Senden
    -- Transmit
    asg_tx_req_ready : o_tx_req_ready <= '1' when s_tx_state = S_TX_IDLE else '0';

    -- data phase: one byte per GMII byte clock
    asg_tx_ready : o_tx_ready <= '1' when s_tx_state = S_TX_DATA and i_tx_clk_en = '1' else '0';

    proc_tx : process(all)
        variable v_len : natural range 0 to 65535;
        variable v_h   : t_byte_array(0 to c_hdr_len - 1);
        variable v_fcs : std_logic_vector(31 downto 0);
    begin
        if i_rst = '1' then
            s_tx_state      <= S_TX_IDLE;
            s_tx_bad        <= '0';
            o_tx_en         <= '0';
            o_tx_er         <= '0';
            o_tx_data       <= (others => '0');
            o_tx_frame      <= '0';
            o_tx_underrun   <= '0';
            o_tx_req_reject <= '0';
        elsif rising_edge(i_clk) then
            o_tx_frame      <= '0';
            o_tx_underrun   <= '0';
            o_tx_req_reject <= '0';
            --
            case s_tx_state is
                --
                when S_TX_IDLE =>
                    if i_tx_req_valid = '1' then
                        v_len := to_integer(unsigned(i_tx_req_len));
                        if v_len = 0 or v_len > g_mtu then
                            o_tx_req_reject <= '1';
                        else
                            hdr_loop : for i in 0 to 5 loop
                                v_h(i)     := i_tx_req_meta.dst_mac(47 - 8*i downto 40 - 8*i);
                                v_h(6 + i) := s_my_mac(47 - 8*i downto 40 - 8*i);
                            end loop hdr_loop;
                            v_h(12)     := i_tx_req_meta.ethertype(15 downto 8);
                            v_h(13)     := i_tx_req_meta.ethertype(7 downto 0);
                            s_tx_hdr    <= v_h;
                            s_tx_last_i <= v_len - 1;
                            s_tx_bad    <= '0';
                            s_tx_k      <= 0;
                            s_tx_state  <= S_TX_PRE;
                        end if;
                    end if;
                --
                when S_TX_PRE =>
                    if i_tx_clk_en = '1' then
                        o_tx_en <= '1';
                        o_tx_er <= '0';
                        if s_tx_k = 7 then
                            o_tx_data  <= x"D5";
                            s_tx_k     <= 0;
                            s_tx_crc   <= (others => '1');
                            s_tx_state <= S_TX_HEADER;
                        else
                            o_tx_data <= x"55";
                            s_tx_k    <= s_tx_k + 1;
                        end if;
                    end if;
                --
                when S_TX_HEADER =>
                    if i_tx_clk_en = '1' then
                        o_tx_en   <= '1';
                        o_tx_data <= s_tx_hdr(0);
                        s_tx_crc  <= f_crc32_byte(s_tx_crc, s_tx_hdr(0));
                        s_tx_hdr  <= s_tx_hdr(1 to c_hdr_len - 1) & x"00";
                        if s_tx_k = c_hdr_len - 1 then
                            s_tx_k     <= 0;
                            s_tx_p     <= 0;
                            s_tx_state <= S_TX_DATA;
                        else
                            s_tx_k <= s_tx_k + 1;
                        end if;
                    end if;
                --
                when S_TX_DATA =>
                    -- o_tx_ready = '1' in exactly these clocks
                    if i_tx_clk_en = '1' then
                        o_tx_en <= '1';
                        if i_tx_valid = '0' then
                            -- underrun: abort frame
                            o_tx_er       <= '1';
                            o_tx_data     <= (others => '0');
                            o_tx_underrun <= '1';
                            s_tx_bad      <= '1';
                            s_tx_k        <= 0;
                            s_tx_state    <= S_TX_FCS;
                        else
                            o_tx_data <= i_tx_data;
                            s_tx_crc  <= f_crc32_byte(s_tx_crc, i_tx_data);
                            if (s_tx_p = s_tx_last_i) /= (i_tx_last = '1') then
                                -- i_tx_last does not match the send job length: abort frame
                                o_tx_er       <= '1';
                                o_tx_underrun <= '1';
                                s_tx_bad      <= '1';
                                s_tx_k        <= 0;
                                s_tx_state    <= S_TX_FCS;
                            elsif s_tx_p = s_tx_last_i then
                                if s_tx_p < c_min_payload - 1 then
                                    s_tx_p     <= s_tx_p + 1;
                                    s_tx_state <= S_TX_PAD;
                                else
                                    s_tx_k     <= 0;
                                    s_tx_state <= S_TX_FCS;
                                end if;
                            else
                                s_tx_p <= s_tx_p + 1;
                            end if;
                        end if;
                    end if;
                --
                when S_TX_PAD =>
                    if i_tx_clk_en = '1' then
                        o_tx_en   <= '1';
                        o_tx_data <= (others => '0');
                        s_tx_crc  <= f_crc32_byte(s_tx_crc, x"00");
                        if s_tx_p = c_min_payload - 1 then
                            s_tx_k     <= 0;
                            s_tx_state <= S_TX_FCS;
                        else
                            s_tx_p <= s_tx_p + 1;
                        end if;
                    end if;
                --
                when S_TX_FCS =>
                    if i_tx_clk_en = '1' then
                        -- aborted frame: non-inverted CRC is certainly a wrong FCS
                        if s_tx_bad = '1' then
                            v_fcs := s_tx_crc;
                        else
                            v_fcs := not s_tx_crc;
                        end if;
                        o_tx_en <= '1';
                        o_tx_er <= '0';
                        case s_tx_k is
                            when 0      => o_tx_data <= v_fcs(7 downto 0);
                            when 1      => o_tx_data <= v_fcs(15 downto 8);
                            when 2      => o_tx_data <= v_fcs(23 downto 16);
                            when others => o_tx_data <= v_fcs(31 downto 24);
                        end case;
                        if s_tx_k = c_fcs_len - 1 then
                            s_tx_k     <= 0;
                            s_tx_state <= S_TX_IFG;
                        else
                            s_tx_k <= s_tx_k + 1;
                        end if;
                    end if;
                --
                when S_TX_IFG =>
                    -- 12 bytes inter-frame gap
                    if i_tx_clk_en = '1' then
                        o_tx_en   <= '0';
                        o_tx_er   <= '0';
                        o_tx_data <= (others => '0');
                        if s_tx_k = 11 then
                            if s_tx_bad = '0' then
                                o_tx_frame <= '1';
                            end if;
                            s_tx_bad   <= '0';
                            s_tx_state <= S_TX_IDLE;
                        else
                            s_tx_k <= s_tx_k + 1;
                        end if;
                    end if;
            --
            end case;
        end if;
    end process proc_tx;

end architecture rtl;
