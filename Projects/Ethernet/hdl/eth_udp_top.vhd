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

-- eth_udp_top.vhd
-- Example top of the chain MAC -> IP -> UDP with transmit and receive buffer for the VT5838
-- (GMII from the base, 1000 Mbit/s). Generics and ports as the former udp_ki_top (only the entity name
-- has to be exchanged), additionally g_mtu. Behavior as the former udp_ki_top:
--   * ARP reply, ICMP echo reply (ping) in eth_ip, UDP reception and transmission in eth_udp
--   * Transmit buffer (eth_tx_buf, g_tx_buf_size bytes): Each change of i_tx_wr writes i_tx_data
--     into the buffer. Each change of i_tx_send sends the whole buffer to the UDP target (last
--     UDP sender, before that g_def_mac/g_def_ip/g_def_port, or fixed target, see below) and empties
--     it. i_tx_port is the UDP target port of this transmission (0 = port of the last sender or, in
--     fixed mode, g_def_port); it is taken over with the send command.
--     If the buffer does not fit into one frame (g_mtu - 28 bytes payload), it goes out in several
--     frames until it is empty. While sending and when the buffer is full, written
--     bytes are discarded. With i_tx_ena = '1', additionally the send command is given every i_tx_period_us
--     microseconds (0 -> g_def_period_us) (empty buffer: nothing).
--   * Receive buffer (eth_rx_buf, g_rx_buf_size bytes, ring buffer): The payload of each valid
--     UDP packet to g_my_port is appended at the end; if a packet no longer fits completely,
--     it is discarded. o_rx_data shows the oldest unread byte (0 if empty),
--     each change of i_rx_rd removes it. o_rx_valid is a pulse per accepted packet.
--   * Fill levels o_tx_level and o_rx_level in bytes
--   * IP : at runtime via i_my_ip (user clock); 0.0.0.0 -> g_my_ip
--   * MAC: the MAC of the base (if valid, /= 0 and unicast), otherwise g_my_mac; the MAC used
--          is available at o_my_mac (user clock)
--   * UDP target (target MAC, target IP, target port): held by this top.
--     As before, it is only set by valid UDP packets to g_my_port (o_rx_pkt/o_rx_meta
--     from eth_udp: sender MAC, IP and port), not by ARP, ping or UDP to other ports.
--     After the Ethernet reset, g_def_mac/g_def_ip/g_def_port apply (as the former udp_ki_top). The target MAC
--     goes with the send job to eth_udp/eth_ip (use_dst_mac = '1'), the peer cache of eth_ip
--     is not used for this; a ping or ARP from another computer therefore does not change it.
--     This is the automatic mode (i_dst_ip = 0.0.0.0).
--   * Fixed UDP target (i_dst_ip /= 0.0.0.0, user clock, e.g. from sysvars): This way several
--     VT5838 in the same network do not send to each other just because they
--     receive the broadcast packets of the others. Target IP = i_dst_ip; target port = i_tx_port, with 0 g_def_port (not the port of the
--     last sender). Target MAC = i_dst_mac (use_dst_mac = '1', peer cache bypassed); with
--     i_dst_mac = 0, eth_ip determines the MAC (use_dst_mac = '0': peer cache if it knows the target IP,
--     otherwise broadcast MAC). With a fixed target IP, the peer cache learns only from ARP/IPv4 packets
--     of the target IP (i_peer_ip of eth_ip, continuously from i_dst_ip, not only with the send command) and
--     updates the MAC if a different one comes from there; packets from other computers do not overwrite
--     it. As long as the target has not yet sent anything, a unicast IP packet goes out in a
--     broadcast frame (or set i_dst_mac). i_dst_mac only applies in fixed mode.
--     Learning from UDP packets continues, but only has an effect in automatic mode; if i_dst_ip
--     becomes 0 again, the learned target applies. Reception does not change.
--     i_dst_ip, i_dst_mac and i_tx_port are taken over together with the send command in eth_tx_buf
--     (parameter, s_cdc_txbuf_param_hold): A transmission (also several frames)
--     runs with a consistent snapshot; a change takes effect from the next send.
--   * LEDs (Ethernet clock, g_led_cycles afterglow): rx = frame received without errors (MAC,
--     independent of the MAC filter), tx = frame sent, err = receive error (FCS, rx_er,
--     length) or aborted transmission (eth_tx_buf).
--   * g_mtu (default 1500) goes to eth_mac, eth_ip and eth_udp (all equal, it holds that
--     MAC >= IP >= UDP).
-- Clock domains: user side i_clk, Ethernet i_eth_clk (125 MHz); MAC, IP and UDP run in the
-- Ethernet clock. Crossings by toggle handshake in eth_rx_buf, eth_tx_buf (there also target port,
-- fixed target IP and MAC as parameters of the send command, tx_buf_inst/s_cdc_txbuf_param_hold[95:0])
-- and here (own IP, MAC used, reset). The s_cdc_*_meta / s_cdc_*_hold registers are excluded in
-- the SDC as clock domain crossings.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_udp_top is
    generic (
        g_my_ip         : std_logic_vector(31 downto 0) := x"C0A86426";      -- 192.168.100.38, if i_my_ip = 0
        g_my_port       : std_logic_vector(15 downto 0) := x"1234";          -- 4660
        g_my_mac        : std_logic_vector(47 downto 0) := x"025658380001";  -- if the base does not supply a valid MAC
        g_def_mac       : std_logic_vector(47 downto 0) := x"FFFFFFFFFFFF";  -- target MAC before the first UDP packet
        g_def_ip        : std_logic_vector(31 downto 0) := x"FFFFFFFF";
        g_def_port      : std_logic_vector(15 downto 0) := x"1234";
        g_tx_buf_size   : positive                      := 1472;             -- transmit buffer in bytes
        g_rx_buf_size   : positive                      := 1472;             -- receive buffer in bytes
        g_us_cycles     : positive                      := 80;               -- i_clk clocks per microsecond
        g_def_period_us : positive                      := 10_000;           -- send cycle, if i_tx_period_us = 0
        g_led_cycles    : natural                       := 6_250_000;        -- LED afterglow, 50 ms @ 125 MHz
        g_mtu           : positive                      := c_default_mtu     -- maximum IP total length (MAC, IP, UDP)
    );
    port (
        -- User side
        i_clk          : in  std_logic;
        i_rst          : in  std_logic;
        i_my_ip        : in  std_logic_vector(31 downto 0) := (others => '0');
        o_my_mac       : out std_logic_vector(47 downto 0) := (others => '0');   -- MAC used (user clock)
        -- Send
        i_tx_data      : in  t_byte;
        i_tx_wr        : in  std_logic                     := '0';   -- toggle: write i_tx_data into the transmit buffer
        i_tx_send      : in  std_logic                     := '0';   -- toggle: send transmit buffer
        i_tx_ena       : in  std_logic                     := '0';
        i_tx_period_us : in  std_logic_vector(31 downto 0) := (others => '0');
        i_tx_port      : in  std_logic_vector(15 downto 0) := (others => '0');
        i_dst_ip       : in  std_logic_vector(31 downto 0) := (others => '0');   -- fixed target IP, 0 = automatic mode
        i_dst_mac      : in  std_logic_vector(47 downto 0) := (others => '0');   -- fixed target MAC, 0 = peer cache
        o_tx_level     : out natural range 0 to g_tx_buf_size := 0;
        -- Receive
        i_rx_rd        : in  std_logic                     := '0';   -- toggle: remove oldest byte from the receive buffer
        o_rx_data      : out t_byte                        := (others => '0');
        o_rx_valid     : out std_logic                     := '0';
        o_rx_level     : out natural range 0 to g_rx_buf_size := 0;
        -- Ethernet (GMII from the base)
        i_eth_clk      : in  std_logic;
        i_eth_rst      : in  std_logic;
        i_mac_valid    : in  std_logic;
        i_mac_value    : in  std_logic_vector(47 downto 0);
        i_rx_clk_en    : in  std_logic;
        i_rx_dv        : in  std_logic;
        i_rx_er        : in  std_logic;
        i_rx_data      : in  t_byte;
        i_tx_clk_en    : in  std_logic;
        o_tx_en        : out std_logic;
        o_tx_er        : out std_logic;
        o_tx_data      : out t_byte;
        -- Status (Ethernet clock, for LEDs)
        o_led_rx       : out std_logic := '0';
        o_led_tx       : out std_logic := '0';
        o_led_err      : out std_logic := '0'
    );
end entity eth_udp_top;

architecture rtl of eth_udp_top is

    -- Ethernet reset synchronized
    signal s_cdc_eth_rst_meta  : std_logic                     := '1';
    signal s_eth_rst           : std_logic                     := '1';

    -- MAC used (Ethernet clock) and its handover to the user clock
    signal s_my_mac            : std_logic_vector(47 downto 0);
    signal s_cdc_mac_out_meta  : std_logic_vector(47 downto 0) := (others => '0');
    signal s_mac_out_q         : std_logic_vector(47 downto 0) := (others => '0');

    -- User -> Ethernet: own IP
    signal s_addr_in           : std_logic_vector(31 downto 0) := (others => '0');
    signal s_addr_tgl          : std_logic                     := '0';
    signal s_cdc_addr_hold     : std_logic_vector(31 downto 0) := (others => '0');
    signal s_cdc_addr_tgl_meta : std_logic                     := '0';
    signal s_addr_tgl_s        : std_logic_vector(1 downto 0)  := (others => '0');
    signal s_my_ip             : std_logic_vector(31 downto 0) := g_my_ip;

    -- User -> Ethernet: fixed target IP as filter of the peer cache (0 = learn from all senders)
    signal s_pdst_in           : std_logic_vector(31 downto 0) := (others => '0');
    signal s_pdst_tgl          : std_logic                     := '0';
    signal s_cdc_pdst_hold     : std_logic_vector(31 downto 0) := (others => '0');
    signal s_cdc_pdst_tgl_meta : std_logic                     := '0';
    signal s_pdst_tgl_s        : std_logic_vector(1 downto 0)  := (others => '0');
    signal s_peer_flt          : std_logic_vector(31 downto 0) := (others => '0');

    -- Send cycle (user clock)
    signal s_ena_d             : std_logic                     := '0';
    signal s_per_us            : unsigned(31 downto 0)         := to_unsigned(g_def_period_us, 32);
    signal s_us_pre            : natural range 0 to g_us_cycles - 1 := 0;
    signal s_us_cnt            : unsigned(31 downto 0)         := (others => '0');
    signal s_cyc               : std_logic;

    -- UDP target (Ethernet clock)
    signal s_dst_mac           : std_logic_vector(47 downto 0) := g_def_mac;
    signal s_dst_ip            : std_logic_vector(31 downto 0) := g_def_ip;
    signal s_dst_port          : std_logic_vector(15 downto 0) := g_def_port;
    signal s_tx_dst_port       : std_logic_vector(15 downto 0);
    signal s_tx_dst_ip         : std_logic_vector(31 downto 0);
    signal s_tx_dst_mac        : std_logic_vector(47 downto 0);
    signal s_tx_use_mac        : std_logic;

    -- Parameters of the send command (taken over with the send command, see eth_tx_buf):
    -- (95:48) i_dst_mac, (47:16) i_dst_ip, (15:0) i_tx_port
    constant c_param_width     : positive                      := 96;
    signal s_user_param        : std_logic_vector(c_param_width - 1 downto 0);
    signal s_p_port            : std_logic_vector(15 downto 0);
    signal s_p_ip              : std_logic_vector(31 downto 0);
    signal s_p_mac             : std_logic_vector(47 downto 0);
    signal s_fixed             : std_logic;

    -- MAC <-> IP
    signal s_mac_rx_data       : t_byte;
    signal s_mac_rx_valid      : std_logic;
    signal s_mac_rx_last       : std_logic;
    signal s_mac_rx_error      : std_logic;
    signal s_mac_rx_meta       : t_eth_meta;
    signal s_mac_req_valid     : std_logic;
    signal s_mac_req_ready     : std_logic;
    signal s_mac_req_meta      : t_eth_tx_meta;
    signal s_mac_req_len       : std_logic_vector(15 downto 0);
    signal s_mac_tx_data       : t_byte;
    signal s_mac_tx_valid      : std_logic;
    signal s_mac_tx_last       : std_logic;
    signal s_mac_tx_ready      : std_logic;
    signal s_mac_frame_ok      : std_logic;
    signal s_mac_frame_err     : std_logic;
    signal s_mac_tx_frame      : std_logic;

    -- IP <-> UDP
    signal s_ip_rx_data        : t_byte;
    signal s_ip_rx_valid       : std_logic;
    signal s_ip_rx_last        : std_logic;
    signal s_ip_rx_error       : std_logic;
    signal s_ip_rx_meta        : t_ip_meta;
    signal s_ip_req_valid      : std_logic;
    signal s_ip_req_ready      : std_logic;
    signal s_ip_req_meta       : t_ip_tx_meta;
    signal s_ip_req_len        : std_logic_vector(15 downto 0);
    signal s_ip_tx_data        : t_byte;
    signal s_ip_tx_valid       : std_logic;
    signal s_ip_tx_last        : std_logic;
    signal s_ip_tx_ready       : std_logic;

    -- UDP <-> buffers
    signal s_udp_rx_data       : t_byte;
    signal s_udp_rx_valid      : std_logic;
    signal s_udp_rx_last       : std_logic;
    signal s_udp_rx_error      : std_logic;
    signal s_udp_rx_meta       : t_udp_meta;
    signal s_udp_rx_pkt        : std_logic;
    signal s_udp_req_valid     : std_logic;
    signal s_udp_req_ready     : std_logic;
    signal s_udp_req_meta      : t_udp_tx_meta;
    signal s_udp_req_len       : std_logic_vector(15 downto 0);
    signal s_udp_tx_data       : t_byte;
    signal s_udp_tx_valid      : std_logic;
    signal s_udp_tx_last       : std_logic;
    signal s_udp_tx_ready      : std_logic;
    signal s_udp_tx_reject     : std_logic;
    signal s_udp_tx_underrun   : std_logic;
    signal s_txb_param         : std_logic_vector(c_param_width - 1 downto 0);
    signal s_txb_abort         : std_logic;
    signal s_txb_abort_evt     : std_logic;

    -- LEDs
    signal s_led_rx_cnt        : natural range 0 to g_led_cycles := 0;
    signal s_led_tx_cnt        : natural range 0 to g_led_cycles := 0;
    signal s_led_err_cnt       : natural range 0 to g_led_cycles := 0;

begin

    ---------------------------------------------------------------------------
    -- Ethernet clock: synchronize reset
    ---------------------------------------------------------------------------
    proc_eth_rst : process(all)
    begin
        if rising_edge(i_eth_clk) then
            s_cdc_eth_rst_meta <= i_eth_rst;
            s_eth_rst          <= s_cdc_eth_rst_meta;
        end if;
    end process proc_eth_rst;

    ---------------------------------------------------------------------------
    -- Ethernet -> user: MAC used for the sysvars
    -- The MAC practically never changes; it is taken over as soon as two
    -- consecutive samples are equal.
    ---------------------------------------------------------------------------
    proc_user_mac_out : process(all)
    begin
        if i_rst = '1' then
            s_cdc_mac_out_meta <= (others => '0');
            s_mac_out_q        <= (others => '0');
            o_my_mac           <= (others => '0');
        elsif rising_edge(i_clk) then
            s_cdc_mac_out_meta <= s_my_mac;
            s_mac_out_q        <= s_cdc_mac_out_meta;
            if s_cdc_mac_out_meta = s_mac_out_q then
                o_my_mac <= s_mac_out_q;
            end if;
        end if;
    end process proc_user_mac_out;

    ---------------------------------------------------------------------------
    -- User -> Ethernet: own IP address
    -- Each change of i_my_ip is held in s_cdc_addr_hold and handed over by
    -- toggle. With rapid successive changes, the last value applies in the end.
    ---------------------------------------------------------------------------
    proc_user_addr : process(all)
    begin
        if i_rst = '1' then
            s_addr_in       <= (others => '0');
            s_addr_tgl      <= '0';
            s_cdc_addr_hold <= (others => '0');
        elsif rising_edge(i_clk) then
            s_addr_in <= i_my_ip;
            if s_addr_in /= s_cdc_addr_hold then
                s_cdc_addr_hold <= s_addr_in;
                s_addr_tgl      <= not s_addr_tgl;
            end if;
        end if;
    end process proc_user_addr;

    proc_eth_addr : process(all)
    begin
        if rising_edge(i_eth_clk) then
            s_cdc_addr_tgl_meta <= s_addr_tgl;
            s_addr_tgl_s        <= s_addr_tgl_s(0) & s_cdc_addr_tgl_meta;
            if s_addr_tgl_s(1) /= s_addr_tgl_s(0) then
                if s_cdc_addr_hold = x"00000000" then
                    s_my_ip <= g_my_ip;
                else
                    s_my_ip <= s_cdc_addr_hold;
                end if;
            end if;
        end if;
    end process proc_eth_addr;

    ---------------------------------------------------------------------------
    -- User -> Ethernet: fixed target IP (i_dst_ip) for the peer cache of eth_ip.
    -- Same procedure as for the own IP (hold register + toggle).
    -- With i_dst_ip = 0 (automatic mode), the peer cache learns from every sender as before.
    ---------------------------------------------------------------------------
    proc_user_pdst : process(all)
    begin
        if i_rst = '1' then
            s_pdst_in       <= (others => '0');
            s_pdst_tgl      <= '0';
            s_cdc_pdst_hold <= (others => '0');
        elsif rising_edge(i_clk) then
            s_pdst_in <= i_dst_ip;
            if s_pdst_in /= s_cdc_pdst_hold then
                s_cdc_pdst_hold <= s_pdst_in;
                s_pdst_tgl      <= not s_pdst_tgl;
            end if;
        end if;
    end process proc_user_pdst;

    proc_eth_pdst : process(all)
    begin
        if rising_edge(i_eth_clk) then
            s_cdc_pdst_tgl_meta <= s_pdst_tgl;
            s_pdst_tgl_s        <= s_pdst_tgl_s(0) & s_cdc_pdst_tgl_meta;
            if s_pdst_tgl_s(1) /= s_pdst_tgl_s(0) then
                s_peer_flt <= s_cdc_pdst_hold;
            end if;
        end if;
    end process proc_eth_pdst;

    ---------------------------------------------------------------------------
    -- User: send cycle. As long as i_tx_ena = '1', every s_per_us microseconds a
    -- send command (the first immediately); ">=" so that a shortened cycle time takes effect immediately.
    ---------------------------------------------------------------------------
    asg_cyc : s_cyc <= '1' when i_tx_ena = '1'
                                and (s_ena_d = '0' or (s_us_pre = g_us_cycles - 1 and s_us_cnt + 1 >= s_per_us))
                       else '0';

    proc_user_cycle : process(all)
    begin
        if i_rst = '1' then
            s_ena_d  <= '0';
            s_per_us <= to_unsigned(g_def_period_us, 32);
            s_us_pre <= 0;
            s_us_cnt <= (others => '0');
        elsif rising_edge(i_clk) then
            s_ena_d <= i_tx_ena;
            if unsigned(i_tx_period_us) = 0 then
                s_per_us <= to_unsigned(g_def_period_us, 32);
            else
                s_per_us <= unsigned(i_tx_period_us);
            end if;
            if i_tx_ena = '1' then
                if s_ena_d = '0' then
                    s_us_pre <= 0;
                    s_us_cnt <= (others => '0');
                elsif s_us_pre = g_us_cycles - 1 then
                    s_us_pre <= 0;
                    if s_us_cnt + 1 >= s_per_us then
                        s_us_cnt <= (others => '0');
                    else
                        s_us_cnt <= s_us_cnt + 1;
                    end if;
                else
                    s_us_pre <= s_us_pre + 1;
                end if;
            end if;
        end if;
    end process proc_user_cycle;

    ---------------------------------------------------------------------------
    -- Layers
    ---------------------------------------------------------------------------
    mac_inst : entity work.eth_mac
        generic map (
            g_my_mac      => g_my_mac,
            g_mtu         => g_mtu,
            g_promiscuous => false)
        port map (
            i_clk           => i_eth_clk,
            i_rst           => s_eth_rst,
            i_mac_valid     => i_mac_valid,
            i_mac_value     => i_mac_value,
            o_my_mac        => s_my_mac,
            i_rx_clk_en     => i_rx_clk_en,
            i_rx_dv         => i_rx_dv,
            i_rx_er         => i_rx_er,
            i_rx_data       => i_rx_data,
            i_tx_clk_en     => i_tx_clk_en,
            o_tx_en         => o_tx_en,
            o_tx_er         => o_tx_er,
            o_tx_data       => o_tx_data,
            o_rx_data       => s_mac_rx_data,
            o_rx_valid      => s_mac_rx_valid,
            o_rx_last       => s_mac_rx_last,
            o_rx_error      => s_mac_rx_error,
            o_rx_meta       => s_mac_rx_meta,
            i_tx_req_valid  => s_mac_req_valid,
            o_tx_req_ready  => s_mac_req_ready,
            i_tx_req_meta   => s_mac_req_meta,
            i_tx_req_len    => s_mac_req_len,
            i_tx_data       => s_mac_tx_data,
            i_tx_valid      => s_mac_tx_valid,
            i_tx_last       => s_mac_tx_last,
            o_tx_ready      => s_mac_tx_ready,
            o_rx_frame_ok   => s_mac_frame_ok,
            o_rx_frame_err  => s_mac_frame_err,
            o_tx_frame      => s_mac_tx_frame,
            o_tx_underrun   => open,
            o_tx_req_reject => open);

    ip_inst : entity work.eth_ip
        generic map (
            g_my_ip => g_my_ip,
            g_mtu   => g_mtu)
        port map (
            i_clk              => i_eth_clk,
            i_rst              => s_eth_rst,
            i_my_ip            => s_my_ip,
            i_peer_ip          => s_peer_flt,
            i_my_mac           => s_my_mac,
            i_rx_data          => s_mac_rx_data,
            i_rx_valid         => s_mac_rx_valid,
            i_rx_last          => s_mac_rx_last,
            i_rx_error         => s_mac_rx_error,
            i_rx_meta          => s_mac_rx_meta,
            o_rx_data          => s_ip_rx_data,
            o_rx_valid         => s_ip_rx_valid,
            o_rx_last          => s_ip_rx_last,
            o_rx_error         => s_ip_rx_error,
            o_rx_meta          => s_ip_rx_meta,
            i_tx_req_valid     => s_ip_req_valid,
            o_tx_req_ready     => s_ip_req_ready,
            i_tx_req_meta      => s_ip_req_meta,
            i_tx_req_len       => s_ip_req_len,
            i_tx_data          => s_ip_tx_data,
            i_tx_valid         => s_ip_tx_valid,
            i_tx_last          => s_ip_tx_last,
            o_tx_ready         => s_ip_tx_ready,
            o_mac_tx_req_valid => s_mac_req_valid,
            i_mac_tx_req_ready => s_mac_req_ready,
            o_mac_tx_req_meta  => s_mac_req_meta,
            o_mac_tx_req_len   => s_mac_req_len,
            o_mac_tx_data      => s_mac_tx_data,
            o_mac_tx_valid     => s_mac_tx_valid,
            o_mac_tx_last      => s_mac_tx_last,
            i_mac_tx_ready     => s_mac_tx_ready,
            o_peer_valid       => open,
            o_peer_ip          => open,
            o_peer_mac         => open,
            o_arp_req          => open,
            o_icmp_req         => open,
            o_src_mac          => open,
            o_src_ip           => open,
            o_frag_drop        => open,
            o_frag_drop_cnt    => open,
            o_tx_req_reject    => open,
            o_tx_underrun      => open,
            o_buf_lock         => open);

    udp_inst : entity work.eth_udp
        generic map (
            g_my_port => g_my_port,
            g_mtu     => g_mtu)
        port map (
            i_clk             => i_eth_clk,
            i_rst             => s_eth_rst,
            i_rx_data         => s_ip_rx_data,
            i_rx_valid        => s_ip_rx_valid,
            i_rx_last         => s_ip_rx_last,
            i_rx_error        => s_ip_rx_error,
            i_rx_meta         => s_ip_rx_meta,
            o_rx_data         => s_udp_rx_data,
            o_rx_valid        => s_udp_rx_valid,
            o_rx_last         => s_udp_rx_last,
            o_rx_error        => s_udp_rx_error,
            o_rx_meta         => s_udp_rx_meta,
            o_rx_pkt          => s_udp_rx_pkt,
            o_rx_pkt_drop     => open,
            i_tx_req_valid    => s_udp_req_valid,
            o_tx_req_ready    => s_udp_req_ready,
            i_tx_req_meta     => s_udp_req_meta,
            i_tx_req_len      => s_udp_req_len,
            i_tx_data         => s_udp_tx_data,
            i_tx_valid        => s_udp_tx_valid,
            i_tx_last         => s_udp_tx_last,
            o_tx_ready        => s_udp_tx_ready,
            o_ip_tx_req_valid => s_ip_req_valid,
            i_ip_tx_req_ready => s_ip_req_ready,
            o_ip_tx_req_meta  => s_ip_req_meta,
            o_ip_tx_req_len   => s_ip_req_len,
            o_ip_tx_data      => s_ip_tx_data,
            o_ip_tx_valid     => s_ip_tx_valid,
            o_ip_tx_last      => s_ip_tx_last,
            i_ip_tx_ready     => s_ip_tx_ready,
            o_tx_req_reject   => s_udp_tx_reject,
            o_tx_underrun     => s_udp_tx_underrun);

    ---------------------------------------------------------------------------
    -- Buffers
    ---------------------------------------------------------------------------
    rx_buf_inst : entity work.eth_rx_buf
        generic map (
            g_size => g_rx_buf_size)
        port map (
            i_eth_clk  => i_eth_clk,
            i_eth_rst  => s_eth_rst,
            i_rx_data  => s_udp_rx_data,
            i_rx_valid => s_udp_rx_valid,
            i_rx_last  => s_udp_rx_last,
            i_rx_error => s_udp_rx_error,
            o_eth_pkt  => open,
            o_eth_drop => open,
            i_clk      => i_clk,
            i_rst      => i_rst,
            i_rd       => i_rx_rd,
            o_data     => o_rx_data,
            o_valid    => o_rx_valid,
            o_level    => o_rx_level);

    -- Abort by the UDP layer (job rejected or underrun): release buffer
    asg_txb_abort : s_txb_abort <= s_udp_tx_reject or s_udp_tx_underrun;

    -- Target data go into the Ethernet clock as parameters with the send command
    asg_user_param : s_user_param <= i_dst_mac & i_dst_ip & i_tx_port;

    tx_buf_inst : entity work.eth_tx_buf
        generic map (
            g_size        => g_tx_buf_size,
            g_max_frame   => g_mtu - 28,
            g_param_width => c_param_width)
        port map (
            i_clk       => i_clk,
            i_rst       => i_rst,
            i_data      => i_tx_data,
            i_wr        => i_tx_wr,
            i_send      => i_tx_send,
            i_send_pls  => s_cyc,
            i_param     => s_user_param,
            o_level     => o_tx_level,
            o_busy      => open,
            i_eth_clk   => i_eth_clk,
            i_eth_rst   => s_eth_rst,
            o_req_valid => s_udp_req_valid,
            i_req_ready => s_udp_req_ready,
            o_req_len   => s_udp_req_len,
            o_param     => s_txb_param,
            o_data      => s_udp_tx_data,
            o_valid     => s_udp_tx_valid,
            o_last      => s_udp_tx_last,
            i_ready     => s_udp_tx_ready,
            i_abort     => s_txb_abort,
            o_eth_done  => open,
            o_eth_abort => s_txb_abort_evt);

    ---------------------------------------------------------------------------
    -- UDP target: last sender (MAC, IP, port) of a valid UDP packet to g_my_port
    ---------------------------------------------------------------------------
    proc_eth_dst : process(all)
    begin
        if s_eth_rst = '1' then
            s_dst_mac  <= g_def_mac;
            s_dst_ip   <= g_def_ip;
            s_dst_port <= g_def_port;
        elsif rising_edge(i_eth_clk) then
            if s_udp_rx_pkt = '1' then
                s_dst_mac  <= s_udp_rx_meta.ip.eth.src_mac;
                s_dst_ip   <= s_udp_rx_meta.ip.src_ip;
                s_dst_port <= s_udp_rx_meta.src_port;
            end if;
        end if;
    end process proc_eth_dst;

    -- Parameters of the running transmission (stable from the first job to the end)
    asg_p_port : s_p_port <= s_txb_param(15 downto 0);
    asg_p_ip   : s_p_ip   <= s_txb_param(47 downto 16);
    asg_p_mac  : s_p_mac  <= s_txb_param(95 downto 48);

    -- fixed mode: target IP of the send command /= 0.0.0.0
    asg_fixed : s_fixed <= '0' when s_p_ip = x"00000000" else '1';

    -- Target port: from the send command; with 0 in automatic mode the port of the last sender,
    -- in fixed mode g_def_port
    asg_tx_dst_port : s_tx_dst_port <= s_p_port   when s_p_port /= x"0000" else
                                       g_def_port when s_fixed = '1'      else
                                       s_dst_port;

    -- Target IP: fixed or remembered UDP target
    asg_tx_dst_ip : s_tx_dst_ip <= s_p_ip when s_fixed = '1' else s_dst_ip;

    -- Target MAC: in automatic mode always the remembered UDP target (peer cache of eth_ip bypassed); fixed
    -- i_dst_mac, with 0 eth_ip decides (peer cache, otherwise broadcast MAC)
    asg_tx_dst_mac : s_tx_dst_mac <= s_p_mac when s_fixed = '1' else s_dst_mac;

    asg_tx_use_mac : s_tx_use_mac <= '0' when s_fixed = '1' and s_p_mac = x"000000000000" else '1';

    asg_udp_req_meta : s_udp_req_meta <= (dst_ip      => s_tx_dst_ip,
                                          dst_port    => s_tx_dst_port,
                                          src_port    => g_my_port,
                                          dst_mac     => s_tx_dst_mac,
                                          use_dst_mac => s_tx_use_mac);

    ---------------------------------------------------------------------------
    -- LEDs: let activity glow on
    ---------------------------------------------------------------------------
    proc_led : process(all)
    begin
        if rising_edge(i_eth_clk) then
            if s_mac_frame_ok = '1' then
                s_led_rx_cnt <= g_led_cycles;
            elsif s_led_rx_cnt /= 0 then
                s_led_rx_cnt <= s_led_rx_cnt - 1;
            end if;
            --
            if s_mac_tx_frame = '1' then
                s_led_tx_cnt <= g_led_cycles;
            elsif s_led_tx_cnt /= 0 then
                s_led_tx_cnt <= s_led_tx_cnt - 1;
            end if;
            --
            if s_mac_frame_err = '1' or s_txb_abort_evt = '1' then
                s_led_err_cnt <= g_led_cycles;
            elsif s_led_err_cnt /= 0 then
                s_led_err_cnt <= s_led_err_cnt - 1;
            end if;
        end if;
    end process proc_led;

    asg_led_rx  : o_led_rx  <= '1' when s_led_rx_cnt /= 0  else '0';
    asg_led_tx  : o_led_tx  <= '1' when s_led_tx_cnt /= 0  else '0';
    asg_led_err : o_led_err <= '1' when s_led_err_cnt /= 0 else '0';

end architecture rtl;
