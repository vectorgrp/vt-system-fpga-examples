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

-- eth_rx_buf.vhd
-- Protocol-neutral receive buffer (packet ring buffer) with clock domain crossing from the Ethernet clock to the
-- user clock. Fits any layer with the Rx stream contract of the README.md (Interfaces between the layers)
-- (eth_mac, eth_ip, eth_udp, later CMP).
--
--   * Ethernet side (i_eth_clk, i_eth_rst): stream i_rx_data/i_rx_valid/i_rx_last/i_rx_error,
--     no ready. Each byte is written immediately into the ring buffer (g_size bytes), the packet
--     only becomes visible with i_rx_last and i_rx_error = '0' (the write pointer then advances by the
--     packet length). If a byte no longer fits into the free space, the rest of the packet is
--     no longer written and the whole packet is discarded with i_rx_last; likewise for
--     i_rx_error = '1'. A packet is thus accepted either completely or not at all.
--     There may be gaps between the bytes, a new packet may begin directly in the clock cycle after
--     i_rx_last. A packet without a byte does not exist in the stream (nothing is accepted).
--     o_eth_pkt / o_eth_drop: 1-clock pulses (Ethernet clock) per accepted or discarded
--     packet (e.g. for LEDs and counters).
--   * User side (i_clk, i_rst): o_data shows the oldest unread byte (0 if the buffer
--     is empty), each change (toggle) of i_rd removes it (no effect if the buffer is empty).
--     o_data follows one clock after the removal. o_level = fill level in bytes.
--     o_valid = 1-clock pulse per accepted packet (one clock after the data becomes visible;
--     if several packets arrive in one handover, a corresponding number of pulses follow one after another).
--   * Pointers run from 0 to 2*g_size-1 (f_rb_* in eth_pkg), so full can be distinguished from empty.
--   * Clock domain crossing (CDC): write pointer (with packet counter) to the user clock and read pointer to the
--     Ethernet clock, each by toggle handshake with acknowledge: A new value is only placed into the
--     s_cdc_*_hold register once the other side has acknowledged the previous one; changes
--     occurring in between are passed over together with the next handover. This keeps
--     the hold register stable while the other side reads it, even if i_rd
--     toggles in every clock. The first synchronizer stages are called s_cdc_*_meta, the data registers
--     s_cdc_*_hold (SDC: false path to *_meta, from *_hold).
--   * Memory: simple dual-port RAM (write in the Ethernet clock, synchronous read in the
--     user clock) -> M10K.
--   * Reset: both sides have their own asynchronous reset (already synchronized).
--     They must be triggered together (as before in the former udp_ki_top).

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_rx_buf is
    generic (
        g_size : positive := 1472   -- buffer size in bytes
    );
    port (
        -- Ethernet side
        i_eth_clk  : in  std_logic;
        i_eth_rst  : in  std_logic;
        i_rx_data  : in  t_byte;
        i_rx_valid : in  std_logic;
        i_rx_last  : in  std_logic;
        i_rx_error : in  std_logic;
        o_eth_pkt  : out std_logic := '0';   -- pulse: packet accepted
        o_eth_drop : out std_logic := '0';   -- pulse: packet discarded (error or no space)
        -- User side
        i_clk      : in  std_logic;
        i_rst      : in  std_logic;
        i_rd       : in  std_logic;          -- toggle: remove oldest byte
        o_data     : out t_byte;
        o_valid    : out std_logic := '0';   -- pulse per accepted packet
        o_level    : out natural range 0 to g_size
    );
end entity eth_rx_buf;

architecture rtl of eth_rx_buf is

    subtype t_ptr is natural range 0 to 2 * g_size - 1;
    subtype t_idx is natural range 0 to g_size - 1;

    -- Memory
    type t_ram is array (0 to g_size - 1) of t_byte;
    signal s_ram                : t_ram;
    signal s_we                 : std_logic;
    signal s_head               : t_byte                       := (others => '0');

    -- Ethernet side
    signal s_wp                 : t_ptr                        := 0;     -- write pointer (accepted packets)
    signal s_wptr               : t_ptr                        := 0;     -- running pointer in the current packet
    signal s_waddr              : t_idx                        := 0;     -- = f_rb_idx(s_wptr)
    signal s_ovf                : std_logic                    := '0';   -- current packet does not fit
    signal s_room               : std_logic;                             -- space for another byte
    signal s_rp_e               : t_ptr                        := 0;     -- copy of the read pointer
    signal s_pkt_cnt            : unsigned(7 downto 0)         := (others => '0');
    signal s_wp_dirty           : std_logic                    := '0';   -- s_wp not yet handed over
    signal s_rxwp_tgl           : std_logic                    := '0';
    signal s_cdc_rxwp_hold      : t_ptr                        := 0;
    signal s_cdc_rxpkt_hold     : unsigned(7 downto 0)         := (others => '0');
    signal s_cdc_rxwp_ack_meta  : std_logic                    := '0';
    signal s_rxwp_ack_sync      : std_logic                    := '0';
    signal s_cdc_rxrp_tgl_meta  : std_logic                    := '0';
    signal s_rxrp_tgl_sync      : std_logic                    := '0';
    signal s_rxrp_ack           : std_logic                    := '0';

    -- User side
    signal s_cdc_rxwp_tgl_meta  : std_logic                    := '0';
    signal s_rxwp_tgl_sync      : std_logic                    := '0';
    signal s_rxwp_ack           : std_logic                    := '0';
    signal s_wp_u               : t_ptr                        := 0;     -- copy of the write pointer
    signal s_pkt_u              : unsigned(7 downto 0)         := (others => '0');
    signal s_pkt_seen           : unsigned(7 downto 0)         := (others => '0');
    signal s_rp                 : t_ptr                        := 0;     -- read pointer
    signal s_rp_dirty           : std_logic                    := '0';   -- s_rp not yet handed over
    signal s_rxrp_tgl           : std_logic                    := '0';
    signal s_cdc_rxrp_hold      : t_ptr                        := 0;
    signal s_cdc_rxrp_ack_meta  : std_logic                    := '0';
    signal s_rxrp_ack_sync      : std_logic                    := '0';
    signal s_rd_d               : std_logic                    := '0';
    signal s_level              : natural range 0 to g_size    := 0;

begin

    ---------------------------------------------------------------------------
    -- Ethernet side: write bytes, accept or discard packet
    ---------------------------------------------------------------------------
    -- Space for another byte: fill level incl. the bytes of the current packet < g_size.
    -- s_rp_e can only grow, so the space can only increase; a late-arriving read pointer is safe.
    asg_room : s_room <= '1' when f_rb_fill(s_wptr, s_rp_e, g_size) < g_size else '0';

    asg_we : s_we <= '1' when i_rx_valid = '1' and s_ovf = '0' and s_room = '1' else '0';

    proc_ram_wr : process(all)
    begin
        if rising_edge(i_eth_clk) then
            if s_we = '1' then
                s_ram(s_waddr) <= i_rx_data;
            end if;
        end if;
    end process proc_ram_wr;

    proc_eth : process(all)
        variable v_wptr  : t_ptr;
        variable v_waddr : t_idx;
        variable v_ovf   : std_logic;
    begin
        if i_eth_rst = '1' then
            s_wp                <= 0;
            s_wptr              <= 0;
            s_waddr             <= 0;
            s_ovf               <= '0';
            s_rp_e              <= 0;
            s_pkt_cnt           <= (others => '0');
            s_wp_dirty          <= '0';
            s_rxwp_tgl          <= '0';
            s_cdc_rxwp_hold     <= 0;
            s_cdc_rxpkt_hold    <= (others => '0');
            s_cdc_rxwp_ack_meta <= '0';
            s_rxwp_ack_sync     <= '0';
            s_cdc_rxrp_tgl_meta <= '0';
            s_rxrp_tgl_sync     <= '0';
            s_rxrp_ack          <= '0';
            o_eth_pkt           <= '0';
            o_eth_drop          <= '0';
        elsif rising_edge(i_eth_clk) then
            o_eth_pkt  <= '0';
            o_eth_drop <= '0';
            --
            -- take over the read pointer from the user clock and acknowledge
            s_cdc_rxrp_tgl_meta <= s_rxrp_tgl;
            s_rxrp_tgl_sync     <= s_cdc_rxrp_tgl_meta;
            if s_rxrp_tgl_sync /= s_rxrp_ack then
                s_rp_e     <= s_cdc_rxrp_hold;
                s_rxrp_ack <= s_rxrp_tgl_sync;
            end if;
            --
            -- write pointer to the user clock: only once the previous handover is acknowledged
            s_cdc_rxwp_ack_meta <= s_rxwp_ack;
            s_rxwp_ack_sync     <= s_cdc_rxwp_ack_meta;
            if s_rxwp_ack_sync = s_rxwp_tgl and s_wp_dirty = '1' then
                s_cdc_rxwp_hold  <= s_wp;
                s_cdc_rxpkt_hold <= s_pkt_cnt;
                s_rxwp_tgl       <= not s_rxwp_tgl;
                s_wp_dirty       <= '0';
            end if;
            --
            -- data stream
            if i_rx_valid = '1' then
                v_wptr  := s_wptr;
                v_waddr := s_waddr;
                v_ovf   := s_ovf;
                if s_we = '1' then
                    v_wptr := f_rb_add(s_wptr, 1, g_size);
                    if s_waddr = g_size - 1 then
                        v_waddr := 0;
                    else
                        v_waddr := s_waddr + 1;
                    end if;
                else
                    v_ovf := '1';
                end if;
                --
                if i_rx_last = '1' then
                    if v_ovf = '0' and i_rx_error = '0' then
                        -- packet complete and error-free: make visible
                        s_wp       <= v_wptr;
                        s_wptr     <= v_wptr;
                        s_waddr    <= v_waddr;
                        s_pkt_cnt  <= s_pkt_cnt + 1;
                        s_wp_dirty <= '1';
                        o_eth_pkt  <= '1';
                    else
                        -- discard: write pointer back to the state before the packet
                        s_wptr     <= s_wp;
                        s_waddr    <= f_rb_idx(s_wp, g_size);
                        o_eth_drop <= '1';
                    end if;
                    s_ovf <= '0';
                else
                    s_wptr  <= v_wptr;
                    s_waddr <= v_waddr;
                    s_ovf   <= v_ovf;
                end if;
            end if;
        end if;
    end process proc_eth;

    ---------------------------------------------------------------------------
    -- User side: take over write pointer, remove bytes, return read pointer
    ---------------------------------------------------------------------------
    asg_level : s_level <= f_rb_fill(s_wp_u, s_rp, g_size);

    asg_level_out : o_level <= s_level;

    proc_user : process(all)
        variable v_wp    : t_ptr;
        variable v_level : natural range 0 to g_size;
    begin
        if i_rst = '1' then
            s_cdc_rxwp_tgl_meta <= '0';
            s_rxwp_tgl_sync     <= '0';
            s_rxwp_ack          <= '0';
            s_wp_u              <= 0;
            s_pkt_u             <= (others => '0');
            s_pkt_seen          <= (others => '0');
            s_rp                <= 0;
            s_rp_dirty          <= '0';
            s_rxrp_tgl          <= '0';
            s_cdc_rxrp_hold     <= 0;
            s_cdc_rxrp_ack_meta <= '0';
            s_rxrp_ack_sync     <= '0';
            s_rd_d              <= '0';
            o_valid             <= '0';
        elsif rising_edge(i_clk) then
            -- take over the write pointer from the Ethernet clock and acknowledge
            s_cdc_rxwp_tgl_meta <= s_rxwp_tgl;
            s_rxwp_tgl_sync     <= s_cdc_rxwp_tgl_meta;
            v_wp := s_wp_u;
            if s_rxwp_tgl_sync /= s_rxwp_ack then
                v_wp       := s_cdc_rxwp_hold;
                s_pkt_u    <= s_cdc_rxpkt_hold;
                s_rxwp_ack <= s_rxwp_tgl_sync;
            end if;
            s_wp_u <= v_wp;
            --
            -- one pulse per newly accepted packet
            o_valid <= '0';
            if s_pkt_seen /= s_pkt_u then
                o_valid    <= '1';
                s_pkt_seen <= s_pkt_seen + 1;
            end if;
            --
            -- read pointer to the Ethernet clock: only once the previous handover is acknowledged
            s_cdc_rxrp_ack_meta <= s_rxrp_ack;
            s_rxrp_ack_sync     <= s_cdc_rxrp_ack_meta;
            if s_rxrp_ack_sync = s_rxrp_tgl and s_rp_dirty = '1' then
                s_cdc_rxrp_hold <= s_rp;
                s_rxrp_tgl      <= not s_rxrp_tgl;
                s_rp_dirty      <= '0';
            end if;
            --
            -- remove oldest byte (only if one is present)
            s_rd_d  <= i_rd;
            v_level := f_rb_fill(v_wp, s_rp, g_size);
            if i_rd /= s_rd_d and v_level > 0 then
                s_rp       <= f_rb_add(s_rp, 1, g_size);
                s_rp_dirty <= '1';
            end if;
        end if;
    end process proc_user;

    -- Read memory (user clock): the oldest unread byte
    proc_ram_rd : process(all)
    begin
        if rising_edge(i_clk) then
            s_head <= s_ram(f_rb_idx(s_rp, g_size));
        end if;
    end process proc_ram_rd;

    asg_data : o_data <= s_head when s_level > 0 else (others => '0');

end architecture rtl;
