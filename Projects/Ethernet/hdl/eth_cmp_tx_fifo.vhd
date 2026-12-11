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

-- eth_cmp_tx_fifo.vhd
-- TX record FIFO of eth_cmp (ported from cmp_gfb_tx_fifo): portable eth_cmp_async_fifo, write side = application
-- clock, read side = Ethernet clock.
--   Write: ready/valid; o_free_dwords = depth - wrusedw. wrusedw already contains every write of the
--          previous clock cycles, so no correction for pending writes is needed. It is conservative:
--          reads become visible a few cycles late, so the value may be too small, never too large.
--   Read : show-ahead (o_q valid while o_empty = '0'), i_rd takes the word.
-- Only the application reset clears the FIFO (FIFO aclr), stretched to 16 application clock cycles so
-- that the Ethernet side always sees it. The producer is reset together with the FIFO, so record framing
-- stays intact. o_rd_clr tells the reader (synchronised to i_rd_clk) that the FIFO is being cleared, so
-- it can drop a partially read record. An Ethernet reset does not touch the FIFO.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_cmp_pkg.all;

entity eth_cmp_tx_fifo is
    generic (g_depth : positive := 2048);   -- DWORDs, power of two
    port (
        -- write side (application)
        i_wr_clk      : in  std_logic;
        i_wr_rst      : in  std_logic;
        i_data        : in  std_logic_vector(31 downto 0);
        i_valid       : in  std_logic;
        o_ready       : out std_logic;
        o_free_dwords : out unsigned(f_log2c(g_depth) downto 0);
        -- read side (Ethernet)
        i_rd_clk      : in  std_logic;
        o_q           : out std_logic_vector(31 downto 0);
        o_empty       : out std_logic;
        i_rd          : in  std_logic;
        o_used_dwords : out unsigned(f_log2c(g_depth) downto 0);
        o_rd_clr      : out std_logic
    );
end entity eth_cmp_tx_fifo;

architecture rtl of eth_cmp_tx_fifo is

    constant c_w      : natural := f_log2c(g_depth);

    signal s_aclr     : std_logic;
    signal s_aclr_wr  : std_logic;
    signal s_wr_clr   : std_logic;
    signal s_rd_clr   : std_logic;
    signal s_wrfull   : std_logic;
    signal s_rdempty  : std_logic;
    signal s_wrreq    : std_logic;
    signal s_rdreq    : std_logic;
    signal s_ready    : std_logic;
    signal s_wrusedw  : std_logic_vector(c_w downto 0);
    signal s_rdusedw  : std_logic_vector(c_w downto 0);

begin

    chk_depth : assert 2 ** c_w = g_depth and g_depth >= 512
        report "eth_cmp_tx_fifo: g_depth must be a power of two >= 512" severity failure;

    aclr_inst : entity work.eth_cmp_rst_stretch
        generic map (
            g_cycles => 16)
        port map (
            i_clk => i_wr_clk,
            i_d   => i_wr_rst,
            o_q   => s_aclr);

    -- write side: blocked during the clear and until the FIFO's own aclr synchroniser has released
    wr_clr_inst : entity work.eth_cmp_sync_bit
        generic map (
            g_init => '1')
        port map (
            i_clk => i_wr_clk,
            i_d   => s_aclr,
            o_q   => s_aclr_wr);
    asg_wr_clr : s_wr_clr <= s_aclr or s_aclr_wr;

    rd_clr_inst : entity work.eth_cmp_sync_bit
        generic map (
            g_init => '1')
        port map (
            i_clk => i_rd_clk,
            i_d   => s_aclr,
            o_q   => s_rd_clr);

    asg_ready : s_ready <= not s_wrfull and not s_wr_clr;
    asg_wrreq : s_wrreq <= i_valid and s_ready;
    asg_rdreq : s_rdreq <= i_rd and not s_rdempty and not s_rd_clr;

    fifo_inst : entity work.eth_cmp_async_fifo
        generic map (
            g_width       => 32,
            g_depth       => g_depth,
            g_sync_stages => 4)
        port map (
            i_aclr    => s_aclr,
            i_wr_clk  => i_wr_clk,
            i_wrreq   => s_wrreq,
            i_data    => i_data,
            o_wrfull  => s_wrfull,
            o_wrusedw => s_wrusedw,
            i_rd_clk  => i_rd_clk,
            i_rdreq   => s_rdreq,
            o_q       => o_q,
            o_rdempty => s_rdempty,
            o_rdusedw => s_rdusedw);

    asg_ready_out   : o_ready       <= s_ready;
    asg_free_dwords : o_free_dwords <= (others => '0') when unsigned(s_wrusedw) >= g_depth else
                                       to_unsigned(g_depth, c_w + 1) - unsigned(s_wrusedw);
    asg_empty       : o_empty       <= s_rdempty or s_rd_clr;
    asg_used_dwords : o_used_dwords <= unsigned(s_rdusedw);
    asg_rd_clr      : o_rd_clr      <= s_rd_clr;

end architecture rtl;
