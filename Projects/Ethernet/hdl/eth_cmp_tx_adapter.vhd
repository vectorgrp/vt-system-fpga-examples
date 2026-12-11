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

-- eth_cmp_tx_adapter.vhd
-- Transmitter of eth_cmp (Ethernet clock), replaces cmp_gfb_gmii_tx: hands one frame of the frame buffer
-- of eth_cmp_tx_builder to the Tx client port of eth_mac.
--   * i_req (pulse, only while o_busy = '0') with i_len (Ethernet payload bytes = CMP message) starts a
--     send job at eth_mac: destination MAC g_dst_mac, EtherType 0x99FE, length i_len. The job is offered
--     in the same cycle (o_req_valid) and held until eth_mac takes it (i_req_ready).
--   * Data phase: the buffer is read via o_addr/i_q with 1 cycle latency. o_valid = '1' during the whole
--     data phase (independent of i_ready, as eth_mac requires); o_addr already points to the next byte
--     when eth_mac takes a byte (i_ready), so a byte is available in every cycle. o_last on byte i_len - 1.
--   * eth_mac adds the Ethernet header (source MAC = own MAC of eth_mac), zero padding to 60 bytes, the
--     FCS and the inter-frame gap.
--   * o_busy = '1' from i_req until eth_mac is idle again (after the inter-frame gap), like the busy of
--     cmp_gfb_gmii_tx, so the builder frees the bank only after the frame. o_done pulses when the last byte
--     is taken by eth_mac (cmp_gfb_gmii_tx: after the last FCS byte).
--   * A rejected job (i_req_reject: length 0 or > g_mtu of eth_mac) or an aborted frame (i_underrun) ends
--     the data phase without o_done; the frame is lost. With the lengths of eth_cmp_tx_builder
--     (<= g_max_frame) and the g_mtu of eth_mac >= g_max_frame neither happens.
--   * i_rst (asynchronous) returns to idle. If eth_mac is not reset at the same time, it aborts a running frame (underrun).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.eth_cmp_pkg.all;

entity eth_cmp_tx_adapter is
    generic (
        g_dst_mac : std_logic_vector(47 downto 0) := x"FFFFFFFFFFFF"   -- destination of all frames
    );
    port (
        i_clk        : in  std_logic;
        i_rst        : in  std_logic;
        -- frame buffer (eth_cmp_tx_builder)
        i_req        : in  std_logic;
        i_len        : in  std_logic_vector(10 downto 0);
        o_addr       : out std_logic_vector(10 downto 0);
        i_q          : in  t_byte;
        o_busy       : out std_logic;
        o_done       : out std_logic := '0';
        -- Tx client of eth_mac: send job
        o_req_valid  : out std_logic;
        i_req_ready  : in  std_logic;
        o_req_meta   : out t_eth_tx_meta;
        o_req_len    : out std_logic_vector(15 downto 0);
        -- Tx client of eth_mac: data
        o_data       : out t_byte;
        o_valid      : out std_logic;
        o_last       : out std_logic;
        i_ready      : in  std_logic;
        -- abort from eth_mac (optional)
        i_req_reject : in  std_logic := '0';
        i_underrun   : in  std_logic := '0'
    );
end entity eth_cmp_tx_adapter;

architecture rtl of eth_cmp_tx_adapter is

    type t_state is (S_IDLE, S_REQ, S_DATA);
    signal s_state : t_state := S_IDLE;

    signal s_len   : unsigned(10 downto 0) := (others => '0');  -- frame bytes (CMP message)
    signal s_p     : unsigned(10 downto 0) := (others => '0');  -- index of the byte at i_q
    signal s_take  : std_logic;

begin

    -- send job: offered directly with i_req, held in S_REQ until eth_mac is ready
    asg_req_valid : o_req_valid <= '1' when (s_state = S_IDLE and i_req = '1') or s_state = S_REQ else '0';
    asg_req_len   : o_req_len   <= "00000" & i_len when s_state = S_IDLE else "00000" & std_logic_vector(s_len);
    asg_req_meta  : o_req_meta  <= (dst_mac => g_dst_mac, ethertype => c_cmp_ethertype);

    -- data: eth_mac takes the byte at i_q while i_ready = '1'; 1 cycle read latency, so the address of
    -- the next byte is presented in the same cycle
    asg_take  : s_take  <= '1' when s_state = S_DATA and i_ready = '1' else '0';
    asg_addr  : o_addr  <= std_logic_vector(s_p + 1) when s_take = '1' else std_logic_vector(s_p);
    asg_data  : o_data  <= i_q;
    asg_valid : o_valid <= '1' when s_state = S_DATA else '0';
    asg_last  : o_last  <= '1' when s_state = S_DATA and s_p = s_len - 1 else '0';

    asg_busy : o_busy <= '1' when s_state /= S_IDLE or i_req = '1' or i_req_ready = '0' else '0';

    proc_tx : process(all)
    begin
        if i_rst = '1' then
            s_state <= S_IDLE;
            s_p     <= (others => '0');
            o_done  <= '0';
        elsif rising_edge(i_clk) then
            o_done <= '0';
            --
            case s_state is
                --
                when S_IDLE =>
                    s_p <= (others => '0');
                    if i_req = '1' then
                        s_len <= unsigned(i_len);
                        if i_req_ready = '1' then
                            s_state <= S_DATA;
                        else
                            s_state <= S_REQ;
                        end if;
                    end if;
                --
                when S_REQ =>
                    if i_req_ready = '1' then
                        s_state <= S_DATA;
                    end if;
                --
                when S_DATA =>
                    if i_req_reject = '1' or i_underrun = '1' then
                        s_state <= S_IDLE;
                    elsif i_ready = '1' then
                        if s_p = s_len - 1 then
                            o_done  <= '1';
                            s_state <= S_IDLE;
                        else
                            s_p <= s_p + 1;
                        end if;
                    end if;
            --
            end case;
        end if;
    end process proc_tx;

end architecture rtl;
