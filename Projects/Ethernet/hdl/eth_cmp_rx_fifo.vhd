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

-- eth_cmp_rx_fifo.vhd
-- RX record FIFO of eth_cmp with commit gate (ported from cmp_gfb_rx_fifo): portable eth_cmp_async_fifo,
-- write side = Ethernet clock, read side = application clock.
--   Write: the writer puts the DWORDs of a record with i_wr and then pulses i_commit (may be in the
--          same cycle as the last i_wr). Only committed DWORDs become visible to the reader.
--          A write while the FIFO is full is not counted: the rest of that record is discarded up to
--          and including its commit, and o_wr_drop pulses once.
--   Read : ready/valid; o_valid = '1' only while committed DWORDs are available, so a record never
--          appears partially and o_valid never drops inside a committed record.
--          o_available_dwords = committed - read, conservative (may lag a few cycles).
-- The commit counter crosses to the read side with a handshake (eth_cmp_sync_bus), together with an
-- epoch bit. Only the application reset (read side) clears the FIFO (FIFO aclr), stretched to 16
-- application clock cycles so that the Ethernet side always sees it. Both sides toggle their epoch once
-- per clear, so stale counter values from before the clear are ignored. A record that was open when the
-- clear came is discarded up to and including its commit. An Ethernet reset does not touch the FIFO.
-- The synchronised clears s_wr_clr / s_rd_clr are evaluated synchronously in proc_wr / proc_rd (they toggle the
-- epoch once per clear and track an open record), so they are not asynchronous resets of these processes.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_cmp_pkg.all;

entity eth_cmp_rx_fifo is
    generic (g_depth : positive := 2048);   -- DWORDs, power of two
    port (
        -- write side (Ethernet)
        i_wr_clk           : in  std_logic;
        i_wr_data          : in  std_logic_vector(31 downto 0);
        i_wr               : in  std_logic;
        i_commit           : in  std_logic;
        o_wr_free_dwords   : out unsigned(f_log2c(g_depth) downto 0);
        o_wr_drop          : out std_logic := '0';
        -- read side (application)
        i_rd_clk           : in  std_logic;
        i_rd_rst           : in  std_logic;
        o_data             : out std_logic_vector(31 downto 0);
        o_valid            : out std_logic;
        i_ready            : in  std_logic;
        o_available_dwords : out unsigned(f_log2c(g_depth) downto 0)
    );
end entity eth_cmp_rx_fifo;

architecture rtl of eth_cmp_rx_fifo is

    constant c_w       : natural := f_log2c(g_depth);

    signal s_aclr      : std_logic;
    signal s_aclr_rd   : std_logic;
    signal s_wr_clr    : std_logic;
    signal s_rd_clr    : std_logic;
    signal s_wrreq     : std_logic;
    signal s_rdreq     : std_logic;
    signal s_rdempty   : std_logic;
    signal s_wrfull    : std_logic;
    signal s_wrusedw   : std_logic_vector(c_w downto 0);
    signal s_valid     : std_logic;

    -- write side
    signal s_wr_clr_d  : std_logic := '1';
    signal s_written   : unsigned(c_w downto 0) := (others => '0');
    signal s_commit    : unsigned(c_w downto 0) := (others => '0');
    signal s_discard   : std_logic := '0';
    signal s_wr_epoch  : std_logic := '0';
    signal s_bus_src   : std_logic_vector(c_w + 1 downto 0);

    -- read side
    signal s_bus_dst   : std_logic_vector(c_w + 1 downto 0);
    signal s_rd_clr_d  : std_logic := '1';
    signal s_rd_epoch  : std_logic := '0';
    signal s_commit_rd : unsigned(c_w downto 0) := (others => '0');
    signal s_read      : unsigned(c_w downto 0) := (others => '0');
    signal s_avail     : unsigned(c_w downto 0);

begin

    chk_depth : assert 2 ** c_w = g_depth and g_depth >= 512
        report "eth_cmp_rx_fifo: g_depth must be a power of two >= 512" severity failure;

    aclr_inst : entity work.eth_cmp_rst_stretch
        generic map (
            g_cycles => 16)
        port map (
            i_clk => i_rd_clk,
            i_d   => i_rd_rst,
            o_q   => s_aclr);

    -- read side: cleared during the clear and until the FIFO's own aclr synchroniser has released
    rd_clr_inst : entity work.eth_cmp_sync_bit
        generic map (
            g_init => '1')
        port map (
            i_clk => i_rd_clk,
            i_d   => s_aclr,
            o_q   => s_aclr_rd);
    asg_rd_clr : s_rd_clr <= s_aclr or s_aclr_rd;

    wr_clr_inst : entity work.eth_cmp_sync_bit
        generic map (
            g_init => '1')
        port map (
            i_clk => i_wr_clk,
            i_d   => s_aclr,
            o_q   => s_wr_clr);

    ---------------------------------------------------------------------------
    -- write side
    ---------------------------------------------------------------------------
    asg_wrreq : s_wrreq <= i_wr and not s_wr_clr and not s_discard and not s_wrfull;

    proc_wr : process(all)
    begin
        if rising_edge(i_wr_clk) then
            o_wr_drop  <= '0';
            s_wr_clr_d <= s_wr_clr;
            if s_wr_clr = '1' then
                s_written <= (others => '0');
                s_commit  <= (others => '0');
                if s_wr_clr_d = '0' then
                    s_wr_epoch <= not s_wr_epoch;
                    if s_written /= s_commit then
                        s_discard <= '1';           -- a record was open: drop its rest
                    end if;
                end if;
                if i_wr = '1' then
                    s_discard <= '1';
                end if;
                if i_commit = '1' then
                    s_discard <= '0';               -- the open record ended during the clear
                end if;
            elsif s_discard = '1' then
                if i_commit = '1' then
                    s_discard <= '0';
                end if;
            elsif i_wr = '1' and s_wrfull = '1' then
                -- FIFO full (must not happen with the writer's accounting): drop the record, keep the framing
                o_wr_drop <= '1';
                if i_commit = '0' then
                    s_discard <= '1';
                end if;
                s_written <= s_commit;          -- forget the words of this record that were written
            else
                if i_wr = '1' then
                    s_written <= s_written + 1;
                end if;
                if i_commit = '1' then
                    if i_wr = '1' then
                        s_commit <= s_written + 1;
                    else
                        s_commit <= s_written;
                    end if;
                end if;
            end if;
        end if;
    end process proc_wr;

    asg_bus_src : s_bus_src <= s_wr_epoch & std_logic_vector(s_commit);

    commit_sync_inst : entity work.eth_cmp_sync_bus
        generic map (
            g_width => c_w + 2)
        port map (
            i_src_clk => i_wr_clk,
            i_d       => s_bus_src,
            i_dst_clk => i_rd_clk,
            o_q       => s_bus_dst,
            o_upd     => open);

    asg_wr_free_dwords : o_wr_free_dwords <= to_unsigned(g_depth, c_w + 1) - unsigned(s_wrusedw);

    ---------------------------------------------------------------------------
    -- FIFO
    ---------------------------------------------------------------------------
    fifo_inst : entity work.eth_cmp_async_fifo
        generic map (
            g_width       => 32,
            g_depth       => g_depth,
            g_sync_stages => 4)
        port map (
            i_aclr    => s_aclr,
            i_wr_clk  => i_wr_clk,
            i_wrreq   => s_wrreq,
            i_data    => i_wr_data,
            o_wrfull  => s_wrfull,
            o_wrusedw => s_wrusedw,
            i_rd_clk  => i_rd_clk,
            i_rdreq   => s_rdreq,
            o_q       => o_data,
            o_rdempty => s_rdempty,
            o_rdusedw => open);

    ---------------------------------------------------------------------------
    -- read side
    ---------------------------------------------------------------------------
    asg_avail : s_avail <= s_commit_rd - s_read;
    asg_valid : s_valid <= '1' when s_avail /= 0 and s_rdempty = '0' and s_rd_clr = '0' else '0';
    asg_rdreq : s_rdreq <= s_valid and i_ready;

    proc_rd : process(all)
    begin
        if rising_edge(i_rd_clk) then
            s_rd_clr_d <= s_rd_clr;
            if s_rd_clr = '1' then
                s_read      <= (others => '0');
                s_commit_rd <= (others => '0');
                if s_rd_clr_d = '0' then
                    s_rd_epoch <= not s_rd_epoch;
                end if;
            else
                if s_bus_dst(c_w + 1) = s_rd_epoch then
                    s_commit_rd <= unsigned(s_bus_dst(c_w downto 0));
                end if;
                if s_rdreq = '1' then
                    s_read <= s_read + 1;
                end if;
            end if;
        end if;
    end process proc_rd;

    asg_valid_out        : o_valid            <= s_valid;
    asg_available_dwords : o_available_dwords <= s_avail when s_rd_clr = '0' else (others => '0');

end architecture rtl;
