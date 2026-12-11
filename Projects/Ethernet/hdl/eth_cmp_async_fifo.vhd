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

-- eth_cmp_async_fifo.vhd
-- Portable asynchronous (dual clock) FIFO in plain VHDL, no vendor primitive. Used by eth_cmp_tx_fifo /
-- eth_cmp_rx_fifo (replaces the former Intel dcfifo, so that eth_cmp also runs on other FPGA families).
-- Port names and behaviour follow the dcfifo as it is used there.
--   Memory : simple dual port RAM with one write clock and one read clock, inferred (block RAM on
--            Intel and AMD/Xilinx). The memory itself has no reset.
--   Pointers: binary pointers with one extra bit (c_w + 1 bits for g_depth = 2 ** c_w words). The Gray
--            coded pointer of the other domain is passed through g_sync_stages registers.
--   Write  : o_wrfull is registered. A write with i_wrreq = '1' while o_wrfull = '1' is ignored.
--            o_wrusedw = words in the FIFO as seen from the write side. It uses the read pointer
--            that arrives late, so it may be too large, never too small: depth - o_wrusedw is a safe
--            number of free words.
--   Read   : show-ahead. o_q is valid while o_rdempty = '0'; i_rdreq takes the word (ignored while
--            o_rdempty = '1'). o_rdusedw = words seen from the read side (may be too small, never too
--            large).
--   Clear  : i_aclr clears the FIFO asynchronously in both domains. The release is synchronised to each
--            clock (two registers), so the FIFO leaves the clear at different times in the two domains.
--            During the clear o_wrfull and o_rdempty are '1'. i_aclr should stay active for at least one
--            period of the slower clock plus the synchroniser delay so that both sides see it; in eth_cmp
--            it is stretched to 16 application clock cycles.
--   Reading and writing the same address from the two clocks happens only while the FIFO is empty
--   (the empty slot is read ahead): the value read then is not used because o_rdempty is still '1' and the
--   read is repeated every clock until the write has crossed. That is why no bypass logic is needed.
-- Register naming for the timing constraints (same scheme as eth_cmp_sync):
--   s_cdc_*_hold : Gray pointer register of the source domain (false path or max delay FROM it)
--   s_cdc_*_meta : first synchroniser register in the destination domain (false path TO it)
-- All bits of one Gray pointer must arrive within one destination clock period (set_max_delay
-- -datapath_only or a bus skew constraint is better than a plain false path).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_cmp_pkg.all;

entity eth_cmp_async_fifo is
    generic (
        g_width       : positive := 32;
        g_depth       : positive := 2048;  -- words, power of two, >= 4
        g_sync_stages : positive := 2      -- registers of the pointer synchronisers, >= 2
    );
    port (
        i_aclr    : in  std_logic;
        -- write side
        i_wr_clk  : in  std_logic;
        i_wrreq   : in  std_logic;
        i_data    : in  std_logic_vector(g_width - 1 downto 0);
        o_wrfull  : out std_logic;
        o_wrusedw : out std_logic_vector(f_log2c(g_depth) downto 0);
        -- read side
        i_rd_clk  : in  std_logic;
        i_rdreq   : in  std_logic;
        o_q       : out std_logic_vector(g_width - 1 downto 0);
        o_rdempty : out std_logic;
        o_rdusedw : out std_logic_vector(f_log2c(g_depth) downto 0)
    );
end entity eth_cmp_async_fifo;

architecture rtl of eth_cmp_async_fifo is

    constant c_w : natural := f_log2c(g_depth);

    type t_mem is array (0 to g_depth - 1) of std_logic_vector(g_width - 1 downto 0);
    type t_gray_pipe is array (0 to g_sync_stages - 2) of unsigned(c_w downto 0);

    function f_bin2gray(b : unsigned) return unsigned is
    begin
        return b xor shift_right(b, 1);
    end function f_bin2gray;

    function f_gray2bin(g : unsigned) return unsigned is
        variable v_b : unsigned(g'range);
    begin
        v_b(g'high) := g(g'high);
        bits : for i in g'high - 1 downto g'low loop
            v_b(i) := v_b(i + 1) xor g(i);
        end loop bits;
        return v_b;
    end function f_gray2bin;

    signal s_mem : t_mem;

    -- reset synchronisers (asynchronous assert, synchronous release)
    signal s_wr_rst_meta : std_logic;
    signal s_wr_rst      : std_logic;
    signal s_rd_rst_meta : std_logic;
    signal s_rd_rst      : std_logic;

    -- write domain
    signal s_wr_ptr         : unsigned(c_w downto 0);
    signal s_wr_ptr_next    : unsigned(c_w downto 0);
    signal s_wr_inc         : std_logic;
    signal s_cdc_wr_gray_hold : unsigned(c_w downto 0);
    signal s_wr_gray_next   : unsigned(c_w downto 0);
    signal s_full           : std_logic;
    signal s_wrusedw        : unsigned(c_w downto 0);
    signal s_cdc_rd_gray_meta : unsigned(c_w downto 0);
    signal s_rd_gray_pipe   : t_gray_pipe;
    signal s_rd_gray_wr     : unsigned(c_w downto 0);   -- read pointer (Gray) in the write domain

    -- read domain
    signal s_rd_ptr         : unsigned(c_w downto 0);
    signal s_rd_ptr_next    : unsigned(c_w downto 0);
    signal s_rd_inc         : std_logic;
    signal s_cdc_rd_gray_hold : unsigned(c_w downto 0);
    signal s_rd_gray_next   : unsigned(c_w downto 0);
    signal s_empty          : std_logic;
    signal s_rdusedw        : unsigned(c_w downto 0);
    signal s_cdc_wr_gray_meta : unsigned(c_w downto 0);
    signal s_wr_gray_pipe   : t_gray_pipe;
    signal s_wr_gray_rd     : unsigned(c_w downto 0);   -- write pointer (Gray) in the read domain
    signal s_q              : std_logic_vector(g_width - 1 downto 0);

    -- do not optimise or retime the synchroniser registers (AMD/Xilinx: ASYNC_REG)
    attribute async_reg : string;
    attribute async_reg of s_cdc_rd_gray_meta : signal is "true";
    attribute async_reg of s_rd_gray_pipe     : signal is "true";
    attribute async_reg of s_cdc_wr_gray_meta : signal is "true";
    attribute async_reg of s_wr_gray_pipe     : signal is "true";
    attribute async_reg of s_wr_rst_meta      : signal is "true";
    attribute async_reg of s_wr_rst           : signal is "true";
    attribute async_reg of s_rd_rst_meta      : signal is "true";
    attribute async_reg of s_rd_rst           : signal is "true";

begin

    chk_depth : assert 2 ** c_w = g_depth and g_depth >= 4
        report "eth_cmp_async_fifo: g_depth must be a power of two >= 4" severity failure;

    chk_stages : assert g_sync_stages >= 2
        report "eth_cmp_async_fifo: g_sync_stages must be >= 2" severity failure;

    ---------------------------------------------------------------------------
    -- reset of both domains: asynchronous assert, synchronous release
    ---------------------------------------------------------------------------
    proc_wr_rst : process(all)
    begin
        if i_aclr = '1' then
            s_wr_rst_meta <= '1';
            s_wr_rst      <= '1';
        elsif rising_edge(i_wr_clk) then
            s_wr_rst_meta <= '0';
            s_wr_rst      <= s_wr_rst_meta;
        end if;
    end process proc_wr_rst;

    proc_rd_rst : process(all)
    begin
        if i_aclr = '1' then
            s_rd_rst_meta <= '1';
            s_rd_rst      <= '1';
        elsif rising_edge(i_rd_clk) then
            s_rd_rst_meta <= '0';
            s_rd_rst      <= s_rd_rst_meta;
        end if;
    end process proc_rd_rst;

    ---------------------------------------------------------------------------
    -- memory (no reset, inferred dual clock RAM)
    ---------------------------------------------------------------------------
    proc_mem_wr : process(all)
    begin
        if rising_edge(i_wr_clk) then
            if s_wr_inc = '1' then
                s_mem(to_integer(s_wr_ptr(c_w - 1 downto 0))) <= i_data;
            end if;
        end if;
    end process proc_mem_wr;

    -- The address of the next word is read in advance: the registered output shows the first word
    -- (show-ahead) and follows the read pointer without a gap.
    proc_mem_rd : process(all)
    begin
        if rising_edge(i_rd_clk) then
            s_q <= s_mem(to_integer(s_rd_ptr_next(c_w - 1 downto 0)));
        end if;
    end process proc_mem_rd;

    ---------------------------------------------------------------------------
    -- write domain
    ---------------------------------------------------------------------------
    asg_wr_inc      : s_wr_inc <= i_wrreq and not s_full;
    asg_wr_ptr_next : s_wr_ptr_next <= s_wr_ptr + 1 when s_wr_inc = '1' else s_wr_ptr;
    asg_wr_gray_nxt : s_wr_gray_next <= f_bin2gray(s_wr_ptr_next);

    proc_wr : process(all)
    begin
        if s_wr_rst = '1' then
            s_wr_ptr           <= (others => '0');
            s_cdc_wr_gray_hold <= (others => '0');
            s_full             <= '1';
            s_wrusedw          <= (others => '0');
        elsif rising_edge(i_wr_clk) then
            s_wr_ptr           <= s_wr_ptr_next;
            s_cdc_wr_gray_hold <= s_wr_gray_next;
            --
            -- full: the next write pointer has caught up with the read pointer (top two bits inverted)
            if s_wr_gray_next = ((not s_rd_gray_wr(c_w)) & (not s_rd_gray_wr(c_w - 1)) &
                                 s_rd_gray_wr(c_w - 2 downto 0)) then
                s_full <= '1';
            else
                s_full <= '0';
            end if;
            --
            s_wrusedw <= s_wr_ptr_next - f_gray2bin(s_rd_gray_wr);
        end if;
    end process proc_wr;

    -- read pointer (Gray) into the write domain
    proc_rd_to_wr : process(all)
    begin
        if s_wr_rst = '1' then
            s_cdc_rd_gray_meta <= (others => '0');
            s_rd_gray_pipe     <= (others => (others => '0'));
        elsif rising_edge(i_wr_clk) then
            s_cdc_rd_gray_meta <= s_cdc_rd_gray_hold;
            s_rd_gray_pipe(0)  <= s_cdc_rd_gray_meta;
            pipe : for i in 1 to g_sync_stages - 2 loop
                s_rd_gray_pipe(i) <= s_rd_gray_pipe(i - 1);
            end loop pipe;
        end if;
    end process proc_rd_to_wr;
    asg_rd_gray_wr : s_rd_gray_wr <= s_rd_gray_pipe(g_sync_stages - 2);

    ---------------------------------------------------------------------------
    -- read domain
    ---------------------------------------------------------------------------
    asg_rd_inc      : s_rd_inc <= i_rdreq and not s_empty;
    asg_rd_ptr_next : s_rd_ptr_next <= s_rd_ptr + 1 when s_rd_inc = '1' else s_rd_ptr;
    asg_rd_gray_nxt : s_rd_gray_next <= f_bin2gray(s_rd_ptr_next);

    proc_rd : process(all)
    begin
        if s_rd_rst = '1' then
            s_rd_ptr           <= (others => '0');
            s_cdc_rd_gray_hold <= (others => '0');
            s_empty            <= '1';
            s_rdusedw          <= (others => '0');
        elsif rising_edge(i_rd_clk) then
            s_rd_ptr           <= s_rd_ptr_next;
            s_cdc_rd_gray_hold <= s_rd_gray_next;
            --
            -- empty: the next read pointer has caught up with the write pointer
            if s_rd_gray_next = s_wr_gray_rd then
                s_empty <= '1';
            else
                s_empty <= '0';
            end if;
            --
            s_rdusedw <= f_gray2bin(s_wr_gray_rd) - s_rd_ptr_next;
        end if;
    end process proc_rd;

    -- write pointer (Gray) into the read domain
    proc_wr_to_rd : process(all)
    begin
        if s_rd_rst = '1' then
            s_cdc_wr_gray_meta <= (others => '0');
            s_wr_gray_pipe     <= (others => (others => '0'));
        elsif rising_edge(i_rd_clk) then
            s_cdc_wr_gray_meta <= s_cdc_wr_gray_hold;
            s_wr_gray_pipe(0)  <= s_cdc_wr_gray_meta;
            pipe : for i in 1 to g_sync_stages - 2 loop
                s_wr_gray_pipe(i) <= s_wr_gray_pipe(i - 1);
            end loop pipe;
        end if;
    end process proc_wr_to_rd;
    asg_wr_gray_rd : s_wr_gray_rd <= s_wr_gray_pipe(g_sync_stages - 2);

    ---------------------------------------------------------------------------
    -- outputs
    ---------------------------------------------------------------------------
    asg_wrfull  : o_wrfull  <= s_full;
    asg_wrusedw : o_wrusedw <= std_logic_vector(s_wrusedw);
    asg_q       : o_q       <= s_q;
    asg_rdempty : o_rdempty <= s_empty;
    asg_rdusedw : o_rdusedw <= std_logic_vector(s_rdusedw);

end architecture rtl;
