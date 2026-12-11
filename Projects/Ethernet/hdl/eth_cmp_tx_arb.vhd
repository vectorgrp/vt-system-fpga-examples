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

-- eth_cmp_tx_arb.vhd
-- Optional helper for eth_cmp (not part of the block itself, ported from cmp_gfb_tx_arb): lets
-- g_writers record writers share one TX record FIFO. Runs in the application clock domain.
--   - A writer that has the grant keeps it until its record is complete, so records never interleave.
--     The record end is taken from header DWORD 3 (f_rec_total_dwords); writers need no "last" signal.
--   - The next grant goes round-robin to the next writer with valid = '1', in the same cycle.
--   - free_dwords is passed to every writer. ready goes only to the writer with the grant.
--     Each writer checks free_dwords itself before it starts a record; if two writers check at the
--     same time and the FIFO runs short, the FIFO stalls via ready and no data is corrupted.
--   - i_rst (asynchronous) returns to idle; the round-robin order restarts with writer 0.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_cmp_pkg.all;

entity eth_cmp_tx_arb is
    generic (
        g_writers : positive := 2
    );
    port (
        i_clk  : in  std_logic;
        i_rst  : in  std_logic;
        i_wr   : in  t_rec_tx_m2s_array(0 to g_writers - 1);
        o_wr   : out t_rec_tx_s2m_array(0 to g_writers - 1);
        o_fifo : out t_rec_tx_m2s;
        i_fifo : in  t_rec_tx_s2m
    );
end entity eth_cmp_tx_arb;

architecture rtl of eth_cmp_tx_arb is

    constant c_max_dwords : natural := 4 + 512;

    signal s_busy  : std_logic := '0';
    signal s_grant : natural range 0 to g_writers - 1 := 0;
    signal s_last  : natural range 0 to g_writers - 1 := g_writers - 1;
    signal s_cnt   : natural range 0 to c_max_dwords - 1 := 0;
    signal s_tot   : natural range 0 to c_max_dwords := 0;

    signal s_owner : natural range 0 to g_writers - 1;
    signal s_act   : std_logic;   -- owner valid: busy, or an idle writer is selected

begin

    -- owner: the granted writer, or in idle the next valid writer after s_last
    proc_sel : process(all)
        variable v_k : natural range 0 to g_writers - 1;
    begin
        s_owner <= s_grant;
        s_act   <= s_busy;
        if s_busy = '0' then
            s_act <= '0';
            writer_loop : for i in g_writers downto 1 loop   -- downto: the nearest writer after s_last wins
                v_k := (s_last + i) mod g_writers;
                if i_wr(v_k).valid = '1' then
                    s_owner <= v_k;
                    s_act   <= '1';
                end if;
            end loop writer_loop;
        end if;
    end process proc_sel;

    asg_fifo : o_fifo <= i_wr(s_owner) when s_act = '1' else c_rec_tx_m2s_idle;

    writers : for k in 0 to g_writers - 1 generate
        asg_wr_free_dwords : o_wr(k).free_dwords <= i_fifo.free_dwords;
        asg_wr_ready       : o_wr(k).ready       <= i_fifo.ready when s_act = '1' and s_owner = k else '0';
    end generate writers;

    proc_arb : process(all)
        variable v_end : boolean;
    begin
        if i_rst = '1' then
            s_busy <= '0';
            s_last <= g_writers - 1;
            s_cnt  <= 0;
        elsif rising_edge(i_clk) then
            if s_act = '1' and i_wr(s_owner).valid = '1' and i_fifo.ready = '1' then
                s_busy  <= '1';
                s_grant <= s_owner;
                if s_cnt = 3 then
                    s_tot <= f_rec_total_dwords(i_wr(s_owner).data);
                    v_end := f_rec_total_dwords(i_wr(s_owner).data) = 4;
                else
                    v_end := s_cnt > 3 and s_cnt = s_tot - 1;
                end if;
                if v_end then
                    s_busy <= '0';
                    s_last <= s_owner;
                    s_cnt  <= 0;
                else
                    s_cnt <= s_cnt + 1;
                end if;
            end if;
        end if;
    end process proc_arb;

end architecture rtl;
