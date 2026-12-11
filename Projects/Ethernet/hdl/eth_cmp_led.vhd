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

-- eth_cmp_led.vhd
-- Optional LED helper for the eth_cmp event pulses (o_tx_frame, o_rx_frame, o_rx_err); not part of eth_cmp
-- itself (ported from cmp_gfb_led; asynchronous reset i_rst).
-- An event while idle starts a blink cycle: LED on for half a period, off for half a period.
-- Events during a cycle start one more cycle when the current one ends. Without events the LED is off.
-- Continuous traffic therefore shows as blinking at g_blink_hz instead of steady light.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity eth_cmp_led is
    generic (
        g_clk_freq_hz : positive := 80_000_000;  -- frequency of i_clk
        g_blink_hz    : positive := 10            -- blink rate during activity
    );
    port (
        i_clk   : in  std_logic;
        i_rst   : in  std_logic;
        i_event : in  std_logic;                  -- event pulse
        o_led   : out std_logic := '0'
    );
end entity eth_cmp_led;

architecture rtl of eth_cmp_led is

    constant c_half : positive := g_clk_freq_hz / (2 * g_blink_hz);  -- cycles per on/off phase

    signal s_cnt     : natural range 0 to 2 * c_half := 0;  -- 0 = idle, else remaining cycles of the cycle
    signal s_pending : std_logic := '0';

begin

    proc_led : process(all)
    begin
        if i_rst = '1' then
            s_cnt     <= 0;
            s_pending <= '0';
            o_led     <= '0';
        elsif rising_edge(i_clk) then
            if s_cnt = 0 then
                if i_event = '1' or s_pending = '1' then
                    s_cnt     <= 2 * c_half;
                    s_pending <= '0';
                    o_led     <= '1';
                end if;
            else
                if i_event = '1' then
                    s_pending <= '1';
                end if;
                s_cnt <= s_cnt - 1;
                if s_cnt - 1 > c_half then
                    o_led <= '1';
                else
                    o_led <= '0';
                end if;
                -- last cycle of the period with a pending event: next cycle starts seamlessly
                if s_cnt = 1 and (s_pending = '1' or i_event = '1') then
                    s_cnt     <= 2 * c_half;
                    s_pending <= '0';
                    o_led     <= '1';
                end if;
            end if;
        end if;
    end process proc_led;

end architecture rtl;
