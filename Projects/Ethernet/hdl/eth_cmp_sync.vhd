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

-- eth_cmp_sync.vhd
-- Clock domain crossing helpers of eth_cmp (ported from cmp_gfb_sync). Register naming for the
-- SDC false paths (same scheme as the other Ethernet layers):
--   s_cdc_*_meta : first synchroniser stage in the destination domain (false path TO it)
--   s_cdc_*_hold : source register that is stable while the destination samples it (false path FROM it)
--
--   eth_cmp_sync_bit   : level, two-stage synchroniser
--   eth_cmp_sync_pulse : single-cycle pulse, toggle based (pulses must be at least ~3 destination cycles apart;
--                        two pulses closer than that can cancel out, then no pulse is seen)
--   eth_cmp_sync_bus   : multi-bit value, request/acknowledge handshake; the destination never sees a
--                        torn value. The value is resampled continuously (latency a few cycles of both clocks).

library ieee;
use ieee.std_logic_1164.all;

entity eth_cmp_sync_bit is
    generic (g_init : std_logic := '0');
    port (
        i_clk : in  std_logic;
        i_d   : in  std_logic;
        o_q   : out std_logic
    );
end entity eth_cmp_sync_bit;

architecture rtl of eth_cmp_sync_bit is
    signal s_cdc_bit_meta : std_logic := g_init;
    signal s_q            : std_logic := g_init;
begin
    proc_sync : process(all)
    begin
        if rising_edge(i_clk) then
            s_cdc_bit_meta <= i_d;
            s_q            <= s_cdc_bit_meta;
        end if;
    end process proc_sync;
    asg_q : o_q <= s_q;
end architecture rtl;

library ieee;
use ieee.std_logic_1164.all;

entity eth_cmp_sync_pulse is
    port (
        i_src_clk : in  std_logic;
        i_pulse   : in  std_logic;
        i_dst_clk : in  std_logic;
        o_pulse   : out std_logic := '0'
    );
end entity eth_cmp_sync_pulse;

architecture rtl of eth_cmp_sync_pulse is
    signal s_cdc_tgl_hold : std_logic := '0';
    signal s_cdc_tgl_meta : std_logic := '0';
    signal s_tgl          : std_logic_vector(1 downto 0) := (others => '0');
begin
    proc_src : process(all)
    begin
        if rising_edge(i_src_clk) then
            if i_pulse = '1' then
                s_cdc_tgl_hold <= not s_cdc_tgl_hold;
            end if;
        end if;
    end process proc_src;

    proc_dst : process(all)
    begin
        if rising_edge(i_dst_clk) then
            s_cdc_tgl_meta <= s_cdc_tgl_hold;
            s_tgl          <= s_tgl(0) & s_cdc_tgl_meta;
            o_pulse        <= s_tgl(1) xor s_tgl(0);
        end if;
    end process proc_dst;
end architecture rtl;

library ieee;
use ieee.std_logic_1164.all;

entity eth_cmp_sync_bus is
    generic (g_width : positive);
    port (
        i_src_clk : in  std_logic;
        i_d       : in  std_logic_vector(g_width - 1 downto 0);
        i_dst_clk : in  std_logic;
        o_q       : out std_logic_vector(g_width - 1 downto 0) := (others => '0');
        o_upd     : out std_logic := '0'   -- destination: pulse when o_q was loaded
    );
end entity eth_cmp_sync_bus;

architecture rtl of eth_cmp_sync_bus is
    signal s_cdc_bus_hold : std_logic_vector(g_width - 1 downto 0) := (others => '0');
    signal s_cdc_req_hold : std_logic := '0';   -- source: request toggle
    signal s_cdc_req_meta : std_logic := '0';
    signal s_req          : std_logic_vector(1 downto 0) := (others => '0');
    signal s_cdc_ack_hold : std_logic := '0';   -- destination: acknowledge = last request taken
    signal s_cdc_ack_meta : std_logic := '0';
    signal s_ack          : std_logic := '0';
begin
    -- source: capture a new value whenever the previous one was acknowledged
    proc_src : process(all)
    begin
        if rising_edge(i_src_clk) then
            s_cdc_ack_meta <= s_cdc_ack_hold;
            s_ack          <= s_cdc_ack_meta;
            if s_ack = s_cdc_req_hold then
                s_cdc_bus_hold <= i_d;
                s_cdc_req_hold <= not s_cdc_req_hold;
            end if;
        end if;
    end process proc_src;

    -- destination: take the value when the request toggle changed (s_cdc_bus_hold is stable since then)
    proc_dst : process(all)
    begin
        if rising_edge(i_dst_clk) then
            o_upd          <= '0';
            s_cdc_req_meta <= s_cdc_req_hold;
            s_req          <= s_req(0) & s_cdc_req_meta;
            if s_req(1) /= s_req(0) then
                o_q            <= s_cdc_bus_hold;
                o_upd          <= '1';
                s_cdc_ack_hold <= s_req(0);
            end if;
        end if;
    end process proc_dst;
end architecture rtl;

library ieee;
use ieee.std_logic_1164.all;

-- eth_cmp_rst_stretch: registered reset level, held for g_cycles clock cycles after i_d was '1'.
-- The output register is named s_cdc_*_hold: it drives asynchronous clears and synchronisers in the
-- other clock domain, so even a one-cycle reset at i_d is seen there. i_d (the reset to be stretched) is a
-- data input sampled at the clock edge, not a reset of this process: the clear starts at the edge, exactly
-- as in cmp_gfb (an asynchronous form would start it up to one clock earlier and changes the
-- reference comparison run_cmp_ref.do, scenario V10).
entity eth_cmp_rst_stretch is
    generic (g_cycles : positive := 16);
    port (
        i_clk : in  std_logic;
        i_d   : in  std_logic;
        o_q   : out std_logic
    );
end entity eth_cmp_rst_stretch;

architecture rtl of eth_cmp_rst_stretch is
    signal s_cnt          : natural range 0 to g_cycles := g_cycles;
    signal s_cdc_rst_hold : std_logic := '1';
begin
    proc_stretch : process(all)
    begin
        if rising_edge(i_clk) then
            if i_d = '1' then
                s_cnt          <= g_cycles;
                s_cdc_rst_hold <= '1';
            elsif s_cnt /= 0 then
                s_cnt          <= s_cnt - 1;
                s_cdc_rst_hold <= '1';
            else
                s_cdc_rst_hold <= '0';
            end if;
        end if;
    end process proc_stretch;
    asg_q : o_q <= s_cdc_rst_hold;
end architecture rtl;
