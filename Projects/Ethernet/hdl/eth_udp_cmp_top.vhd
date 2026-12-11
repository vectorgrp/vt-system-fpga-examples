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

-- eth_udp_cmp_top.vhd
-- Example top of the chain MAC -> IP -> UDP -> CMP (CMP messages as UDP payload) with a small demo
-- application for the VT5838 (GMII from the base, 1000 Mbit/s). Counterpart of eth_cmp_top (raw Ethernet,
-- EtherType 0x99FE): the CMP block is the same (eth_cmp), but it is connected to the client side of eth_udp
-- instead of the client port of eth_mac, so every CMP message travels in one UDP datagram (CMP specification
-- 6.4.2: UDP without IP fragmentation, therefore at most g_mtu - 28 = 1472 bytes per message). A computer
-- without a raw-Ethernet capture path (e.g. a CAPL UDP socket in CANoe) can be the data sink.
--   * ARP reply and ICMP echo reply (ping) are handled by eth_ip, UDP datagrams to g_my_port go to eth_cmp.
--   * Data sink: the destination of all sent datagrams (MAC, IP, port) is the sender of the last valid UDP
--     datagram to g_my_port (e.g. the Data Sink Ready message of the data sink). As long as no datagram has
--     been received, nothing is sent: the CMP messages are taken from eth_cmp and discarded (the same as
--     without Data Sink Ready). There is no fixed destination.
--   * Frame size: i_max_frame_bytes of eth_cmp is set to g_mtu - 28 (one CMP message per UDP datagram).
-- Demo application (user clock i_clk, all of it can be replaced by own logic on the record FIFOs):
--   * Generator: with i_tx_ena = '1' one record is written into the Tx record FIFO every i_tx_period_us
--     microseconds (0 -> 1000 us). Record: timestamp (i_timestamp), InterfaceId 1, VendorPayloadType 1,
--     payload of i_tx_len bytes (1 .. 1444 with UDP; longer records are discarded and counted in
--     o_tx_oversize_count): the first 4 bytes are the record counter (little endian),
--     byte n (n >= 4) = n mod 256. eth_cmp sends the records as Captured Data Messages once a data sink has
--     announced itself (Data Sink Ready) or with i_wait_dsr = '0' (then only after the first datagram).
--   * Sink: all received records (Transmit Data Messages of the data sink) are read from the Rx record
--     FIFO and counted (o_rx_count); o_rx_first is the first payload DWORD of the last record.
--   * Echo: with i_echo_ena = '1' every received record is also written into the Tx record FIFO (flags
--     cleared), so the data sink gets its own vendor data back. Records from generator and echo share the
--     Tx record FIFO via eth_cmp_tx_arb. Echo starts a record only when the FIFO can take the longest
--     record; otherwise the Rx FIFO waits.
--   * i_clear_status: each change clears the counters of eth_cmp and of the demo.
--   * LEDs from the event pulses of eth_cmp (eth_cmp_led).
-- Generics g_vendor_id / g_device_id / g_stream_id go to eth_cmp, g_mtu to all layers (same value). The own
-- IP is i_my_ip (user clock, 0.0.0.0 -> g_my_ip); the own MAC is the MAC of the base (valid, /= 0 and
-- unicast), otherwise g_my_mac; the MAC used is at o_my_mac (user clock).
-- Clock domains: user side i_clk, Ethernet i_eth_clk (125 MHz); MAC, IP, UDP, the adapter and the CMP
-- builder / parser run in the Ethernet clock, the record FIFOs of eth_cmp cross to i_clk. The s_cdc_*_meta /
-- s_cdc_*_hold registers (here and in eth_cmp) are excluded in the SDC as clock domain crossings.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.eth_cmp_pkg.all;

entity eth_udp_cmp_top is
    generic (
        g_my_ip      : std_logic_vector(31 downto 0) := x"C0A86426";      -- 192.168.100.38, if i_my_ip = 0
        g_my_port    : std_logic_vector(15 downto 0) := x"1234";          -- own UDP port (4660)
        g_my_mac     : std_logic_vector(47 downto 0) := x"025658380001";  -- if the base does not supply a valid MAC
        g_vendor_id  : std_logic_vector(15 downto 0) := x"002D";
        g_device_id  : std_logic_vector(15 downto 0) := x"5838";
        g_stream_id  : std_logic_vector(7 downto 0)  := x"01";
        g_us_cycles  : positive                      := 80;               -- i_clk clocks per microsecond
        g_mtu        : positive                      := c_default_mtu;    -- maximum IP total length (MAC, IP, UDP, CMP)
        g_use_link   : boolean                       := true              -- false: ignore i_link_up (see eth_cmp)
    );
    port (
        -- User side
        i_clk                : in  std_logic;
        i_rst                : in  std_logic;
        i_my_ip              : in  std_logic_vector(31 downto 0) := (others => '0');   -- 0 -> g_my_ip
        i_timestamp          : in  std_logic_vector(63 downto 0) := (others => '0');   -- module time in ns
        o_my_mac             : out std_logic_vector(47 downto 0) := (others => '0');   -- MAC used (user clock)
        -- Demo application
        i_tx_ena             : in  std_logic                     := '0';   -- 1 = write a record cyclically
        i_tx_period_us       : in  std_logic_vector(31 downto 0) := (others => '0');   -- 0 -> 1000 us
        i_tx_len             : in  std_logic_vector(15 downto 0) := x"0010";           -- payload bytes, 1 .. 1472
        i_echo_ena           : in  std_logic                     := '0';   -- 1 = send received records back
        -- CMP configuration
        i_wait_dsr           : in  std_logic                     := '1';   -- 1 = send only while a data sink is ready
        i_accu_ena           : in  std_logic                     := '1';   -- 1 = several records in one datagram
        i_accu_timeout_us    : in  std_logic_vector(31 downto 0) := std_logic_vector(to_unsigned(1000, 32));
        i_clear_status       : in  std_logic                     := '0';   -- toggle: clear counters
        -- Status (user clock)
        o_data_sink_ready    : out std_logic                     := '0';
        o_tx_count           : out std_logic_vector(31 downto 0) := (others => '0');   -- records written
        o_rx_count           : out std_logic_vector(31 downto 0) := (others => '0');   -- records received
        o_rx_first           : out std_logic_vector(31 downto 0) := (others => '0');   -- first payload DWORD of the last record
        o_tx_dropped_count   : out std_logic_vector(31 downto 0) := (others => '0');
        o_tx_oversize_count  : out std_logic_vector(31 downto 0) := (others => '0');
        o_rx_dropped_count   : out std_logic_vector(31 downto 0) := (others => '0');
        o_rx_frame_err_count : out std_logic_vector(31 downto 0) := (others => '0');
        -- Ethernet (GMII from the base)
        i_eth_clk            : in  std_logic;
        i_eth_rst            : in  std_logic;
        i_link_up            : in  std_logic                     := '1';
        i_mac_valid          : in  std_logic;
        i_mac_value          : in  std_logic_vector(47 downto 0);
        i_rx_clk_en          : in  std_logic;
        i_rx_dv              : in  std_logic;
        i_rx_er              : in  std_logic;
        i_rx_data            : in  t_byte;
        i_tx_clk_en          : in  std_logic;
        o_tx_en              : out std_logic;
        o_tx_er              : out std_logic;
        o_tx_data            : out t_byte;
        -- LEDs (user clock)
        o_led_rx             : out std_logic := '0';
        o_led_tx             : out std_logic := '0';
        o_led_err            : out std_logic := '0'
    );
end entity eth_udp_cmp_top;

architecture rtl of eth_udp_cmp_top is

    constant c_iface_id    : std_logic_vector(31 downto 0) := x"00000001";
    constant c_vendor_type : std_logic_vector(15 downto 0) := x"0001";
    constant c_max_dwords  : natural                        := 4 + (c_tx_max_payload + 3) / 4;   -- longest record
    -- one CMP message per UDP datagram
    constant c_max_frame   : std_logic_vector(10 downto 0) := std_logic_vector(to_unsigned(f_min(g_mtu - 28, c_eth_max_payload), 11));

    -- Ethernet reset synchronized (for the layers; eth_cmp synchronizes it itself)
    signal s_cdc_eth_rst_meta : std_logic := '1';
    signal s_eth_rst          : std_logic := '1';

    -- MAC used (Ethernet clock) and its handover to the user clock
    signal s_my_mac           : std_logic_vector(47 downto 0);
    signal s_cdc_mac_out_meta : std_logic_vector(47 downto 0) := (others => '0');
    signal s_mac_out_q        : std_logic_vector(47 downto 0) := (others => '0');

    -- User -> Ethernet: own IP
    signal s_addr_in           : std_logic_vector(31 downto 0) := (others => '0');
    signal s_addr_tgl          : std_logic                     := '0';
    signal s_cdc_addr_hold     : std_logic_vector(31 downto 0) := (others => '0');
    signal s_cdc_addr_tgl_meta : std_logic                     := '0';
    signal s_addr_tgl_s        : std_logic_vector(1 downto 0)  := (others => '0');
    signal s_my_ip             : std_logic_vector(31 downto 0) := g_my_ip;

    -- eth_mac <-> eth_ip
    signal s_mac_rx_data      : t_byte;
    signal s_mac_rx_valid     : std_logic;
    signal s_mac_rx_last      : std_logic;
    signal s_mac_rx_error     : std_logic;
    signal s_mac_rx_meta      : t_eth_meta;
    signal s_mac_req_valid    : std_logic;
    signal s_mac_req_ready    : std_logic;
    signal s_mac_req_meta     : t_eth_tx_meta;
    signal s_mac_req_len      : std_logic_vector(15 downto 0);
    signal s_mac_tx_data      : t_byte;
    signal s_mac_tx_valid     : std_logic;
    signal s_mac_tx_last      : std_logic;
    signal s_mac_tx_ready     : std_logic;

    -- eth_ip <-> eth_udp
    signal s_ip_rx_data       : t_byte;
    signal s_ip_rx_valid      : std_logic;
    signal s_ip_rx_last       : std_logic;
    signal s_ip_rx_error      : std_logic;
    signal s_ip_rx_meta       : t_ip_meta;
    signal s_ip_req_valid     : std_logic;
    signal s_ip_req_ready     : std_logic;
    signal s_ip_req_meta      : t_ip_tx_meta;
    signal s_ip_req_len       : std_logic_vector(15 downto 0);
    signal s_ip_tx_data       : t_byte;
    signal s_ip_tx_valid      : std_logic;
    signal s_ip_tx_last       : std_logic;
    signal s_ip_tx_ready      : std_logic;

    -- eth_udp <-> adapter
    signal s_udp_rx_data      : t_byte;
    signal s_udp_rx_valid     : std_logic;
    signal s_udp_rx_last      : std_logic;
    signal s_udp_rx_error     : std_logic;
    signal s_udp_rx_meta      : t_udp_meta;
    signal s_udp_rx_pkt       : std_logic;
    signal s_udp_req_valid    : std_logic;
    signal s_udp_req_ready    : std_logic;
    signal s_udp_req_meta     : t_udp_tx_meta;
    signal s_udp_tx_data      : t_byte;
    signal s_udp_tx_valid     : std_logic;
    signal s_udp_tx_last      : std_logic;
    signal s_udp_tx_ready     : std_logic;
    signal s_udp_tx_reject    : std_logic;
    signal s_udp_tx_underrun  : std_logic;

    -- adapter <-> eth_cmp (the interface eth_cmp expects at the client port of eth_mac)
    signal s_cmp_rx_meta      : t_eth_meta;
    signal s_cmp_req_valid    : std_logic;
    signal s_cmp_req_ready    : std_logic;
    signal s_cmp_req_meta     : t_eth_tx_meta;
    signal s_cmp_req_len      : std_logic_vector(15 downto 0);
    signal s_cmp_tx_data      : t_byte;
    signal s_cmp_tx_valid     : std_logic;
    signal s_cmp_tx_last      : std_logic;
    signal s_cmp_tx_ready     : std_logic;

    -- destination of the sent datagrams: sender of the last valid UDP datagram (Ethernet clock)
    signal s_dst_known        : std_logic                      := '0';
    signal s_dst_mac          : std_logic_vector(47 downto 0)  := (others => '0');
    signal s_dst_ip           : std_logic_vector(31 downto 0)  := (others => '0');
    signal s_dst_port         : std_logic_vector(15 downto 0)  := (others => '0');
    -- running send job: accepted by eth_cmp's builder, '1' = discarded (no destination yet)
    signal s_job_act          : std_logic                      := '0';
    signal s_job_drop         : std_logic                      := '0';

    -- record FIFOs of eth_cmp
    signal s_fifo_tx_m2s      : t_rec_tx_m2s;
    signal s_fifo_tx_s2m      : t_rec_tx_s2m;
    signal s_fifo_rx_m2s      : t_rec_rx_m2s;
    signal s_fifo_rx_s2m      : t_rec_rx_s2m;

    -- writers of the Tx record FIFO: 0 = generator, 1 = echo
    signal s_wr_m2s           : t_rec_tx_m2s_array(0 to 1);
    signal s_wr_s2m           : t_rec_tx_s2m_array(0 to 1);
    signal s_gen_m2s          : t_rec_tx_m2s;
    signal s_echo_m2s         : t_rec_tx_m2s;

    -- events and status of eth_cmp
    signal s_ev_tx            : std_logic;
    signal s_ev_rx            : std_logic;
    signal s_ev_err           : std_logic;

    -- clear status: change of i_clear_status
    signal s_clr_q            : std_logic := '0';
    signal s_clr              : std_logic;

    -- generator
    type t_gen_state is (gen_idle, gen_write);
    signal s_gen_state        : t_gen_state                    := gen_idle;
    signal s_us_pre           : natural range 0 to g_us_cycles - 1 := 0;
    signal s_us_cnt           : unsigned(31 downto 0)          := (others => '0');
    signal s_pend             : std_logic                      := '0';
    signal s_gen_cnt          : natural range 0 to c_max_dwords - 1 := 0;
    signal s_gen_len          : natural range 1 to c_tx_max_payload := 16;
    signal s_gen_total        : natural range 5 to c_max_dwords := 5;
    signal s_gen_ts           : std_logic_vector(63 downto 0)  := (others => '0');
    signal s_tx_cnt           : unsigned(31 downto 0)          := (others => '0');

    -- sink / echo
    signal s_r_cnt            : natural range 0 to 2047        := 0;   -- DWORD index inside the received record
    signal s_r_total          : natural range 4 to 2047        := 4;
    signal s_rec_echo         : std_logic                      := '0';
    signal s_echo_go          : std_logic                      := '0';
    signal s_rx_cnt           : unsigned(31 downto 0)          := (others => '0');
    signal s_rx_first         : std_logic_vector(31 downto 0)  := (others => '0');

    -- Payload DWORD j of a generated record: first DWORD = counter, byte n = n mod 256, lanes behind the
    -- payload length are 0
    function f_payload_dword(j : natural; cnt : unsigned(31 downto 0); len : natural) return std_logic_vector is
        variable v_w : std_logic_vector(31 downto 0);
        variable v_n : natural;
    begin
        v_w := (others => '0');
        lanes : for i in 0 to 3 loop
            v_n := 4 * j + i;
            if v_n < len then
                if j = 0 then
                    v_w(8 * i + 7 downto 8 * i) := std_logic_vector(cnt(8 * i + 7 downto 8 * i));
                else
                    v_w(8 * i + 7 downto 8 * i) := std_logic_vector(to_unsigned(v_n mod 256, 8));
                end if;
            end if;
        end loop lanes;
        return v_w;
    end function f_payload_dword;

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
    -- Layers: eth_mac -> eth_ip -> eth_udp, eth_cmp behind an adapter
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
            o_rx_frame_ok   => open,
            o_rx_frame_err  => open,
            o_tx_frame      => open,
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
            i_peer_ip          => (others => '0'),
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
            i_tx_req_len      => s_cmp_req_len,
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
    -- Adapter eth_udp <-> eth_cmp (Ethernet clock)
    -- Rx: the UDP payload is the CMP message; for eth_cmp it looks like a frame with EtherType 0x99FE
    -- (the stream is passed on unchanged, only the meta data is replaced).
    -- Tx: the send job and the data of eth_cmp go to eth_udp one to one; the destination comes from the
    -- remembered sender. Without a destination the job is accepted and its bytes are discarded.
    ---------------------------------------------------------------------------
    asg_cmp_rx_meta : s_cmp_rx_meta <= (dst_mac   => s_udp_rx_meta.ip.eth.dst_mac,
                                        src_mac   => s_udp_rx_meta.ip.eth.src_mac,
                                        ethertype => c_ethertype_cmp);

    -- destination: sender (MAC, IP, port) of the last valid UDP datagram to g_my_port
    proc_eth_dst : process(all)
    begin
        if s_eth_rst = '1' then
            s_dst_known <= '0';
            s_dst_mac   <= (others => '0');
            s_dst_ip    <= (others => '0');
            s_dst_port  <= (others => '0');
        elsif rising_edge(i_eth_clk) then
            if s_udp_rx_pkt = '1' then
                s_dst_known <= '1';
                s_dst_mac   <= s_udp_rx_meta.ip.eth.src_mac;
                s_dst_ip    <= s_udp_rx_meta.ip.src_ip;
                s_dst_port  <= s_udp_rx_meta.src_port;
            end if;
        end if;
    end process proc_eth_dst;

    asg_udp_req_meta : s_udp_req_meta <= (dst_ip      => s_dst_ip,
                                          dst_port    => s_dst_port,
                                          src_port    => g_my_port,
                                          dst_mac     => s_dst_mac,
                                          use_dst_mac => '1');

    -- send job: forwarded to eth_udp only with a known destination; otherwise taken at once (the
    -- data phase is then swallowed, see s_job_drop)
    asg_udp_req_valid : s_udp_req_valid <= s_cmp_req_valid and s_dst_known;
    asg_cmp_req_ready : s_cmp_req_ready <= s_udp_req_ready when s_dst_known = '1' else '1';

    -- running job: set when eth_cmp's job is taken, cleared with its last byte or an abort
    proc_job : process(all)
    begin
        if s_eth_rst = '1' then
            s_job_act  <= '0';
            s_job_drop <= '0';
        elsif rising_edge(i_eth_clk) then
            if s_job_act = '0' then
                if s_cmp_req_valid = '1' and s_cmp_req_ready = '1' then
                    s_job_act  <= '1';
                    s_job_drop <= not s_dst_known;
                end if;
            elsif (s_cmp_tx_valid = '1' and s_cmp_tx_ready = '1' and s_cmp_tx_last = '1')
                  or s_udp_tx_reject = '1' or s_udp_tx_underrun = '1' then
                s_job_act  <= '0';
                s_job_drop <= '0';
            end if;
        end if;
    end process proc_job;

    -- data: to eth_udp, or swallowed (ready at once) for a discarded job
    asg_udp_tx_data  : s_udp_tx_data  <= s_cmp_tx_data;
    asg_udp_tx_last  : s_udp_tx_last  <= s_cmp_tx_last;
    asg_udp_tx_valid : s_udp_tx_valid <= s_cmp_tx_valid and not s_job_drop;
    asg_cmp_tx_ready : s_cmp_tx_ready <= '1' when s_job_drop = '1' else s_udp_tx_ready;

    cmp_inst : entity work.eth_cmp
        generic map (
            g_dst_mac   => x"FFFFFFFFFFFF",   -- not used, the destination is the UDP target
            g_vendor_id => g_vendor_id,
            g_device_id => g_device_id,
            g_stream_id => g_stream_id,
            g_mtu       => g_mtu - 28,     -- largest CMP message = UDP payload (limits TX records, one per datagram)
            g_use_link  => g_use_link)
        port map (
            i_clk                        => i_clk,
            i_rst                        => i_rst,
            i_eth_clk                    => i_eth_clk,
            i_eth_rst                    => i_eth_rst,
            i_mac_rx_data                => s_udp_rx_data,
            i_mac_rx_valid               => s_udp_rx_valid,
            i_mac_rx_last                => s_udp_rx_last,
            i_mac_rx_error               => s_udp_rx_error,
            i_mac_rx_meta                => s_cmp_rx_meta,
            o_mac_tx_req_valid           => s_cmp_req_valid,
            i_mac_tx_req_ready           => s_cmp_req_ready,
            o_mac_tx_req_meta            => s_cmp_req_meta,
            o_mac_tx_req_len             => s_cmp_req_len,
            o_mac_tx_data                => s_cmp_tx_data,
            o_mac_tx_valid               => s_cmp_tx_valid,
            o_mac_tx_last                => s_cmp_tx_last,
            i_mac_tx_ready               => s_cmp_tx_ready,
            i_mac_tx_req_reject          => s_udp_tx_reject,
            i_mac_tx_underrun            => s_udp_tx_underrun,
            i_link_up                    => i_link_up,
            i_tx                         => s_fifo_tx_m2s,
            o_tx                         => s_fifo_tx_s2m,
            o_rx                         => s_fifo_rx_m2s,
            i_rx                         => s_fifo_rx_s2m,
            i_wait_for_data_sink_ready   => i_wait_dsr,
            i_accumulation_enable        => i_accu_ena,
            i_accumulation_timeout_us    => i_accu_timeout_us,
            i_max_frame_bytes            => c_max_frame,
            i_clear_status               => s_clr,
            o_data_sink_ready            => o_data_sink_ready,
            o_tx_oversize                => open,
            o_rx_overflow                => open,
            o_tx_dropped_count           => o_tx_dropped_count,
            o_tx_oversize_count          => o_tx_oversize_count,
            o_rx_dropped_count           => o_rx_dropped_count,
            o_rx_frame_err_count         => o_rx_frame_err_count,
            o_tx_frame                   => s_ev_tx,
            o_rx_frame                   => s_ev_rx,
            o_rx_err                     => s_ev_err);

    ---------------------------------------------------------------------------
    -- Demo application: Tx record FIFO shared by generator (0) and echo (1)
    ---------------------------------------------------------------------------
    arb_inst : entity work.eth_cmp_tx_arb
        generic map (
            g_writers => 2)
        port map (
            i_clk  => i_clk,
            i_rst  => i_rst,
            i_wr   => s_wr_m2s,
            o_wr   => s_wr_s2m,
            o_fifo => s_fifo_tx_m2s,
            i_fifo => s_fifo_tx_s2m);

    asg_wr_m2s_0 : s_wr_m2s(0) <= s_gen_m2s;
    asg_wr_m2s_1 : s_wr_m2s(1) <= s_echo_m2s;

    ---------------------------------------------------------------------------
    -- Clear status: every change of i_clear_status gives one pulse
    ---------------------------------------------------------------------------
    proc_clear : process(all)
    begin
        if i_rst = '1' then
            s_clr_q <= '0';
        elsif rising_edge(i_clk) then
            s_clr_q <= i_clear_status;
        end if;
    end process proc_clear;

    asg_clr : s_clr <= s_clr_q xor i_clear_status;

    ---------------------------------------------------------------------------
    -- Generator: one record per period
    ---------------------------------------------------------------------------
    proc_gen_timer : process(all)
        variable v_period : unsigned(31 downto 0);
    begin
        if i_rst = '1' then
            s_us_pre <= 0;
            s_us_cnt <= (others => '0');
            s_pend   <= '0';
        elsif rising_edge(i_clk) then
            v_period := unsigned(i_tx_period_us);
            if v_period = 0 then
                v_period := to_unsigned(1000, 32);
            end if;
            --
            if i_tx_ena = '0' then
                s_us_pre <= 0;
                s_us_cnt <= (others => '0');
                s_pend   <= '0';
            else
                if s_us_pre = g_us_cycles - 1 then
                    s_us_pre <= 0;
                    if s_us_cnt + 1 >= v_period then
                        s_us_cnt <= (others => '0');
                        s_pend   <= '1';
                    else
                        s_us_cnt <= s_us_cnt + 1;
                    end if;
                else
                    s_us_pre <= s_us_pre + 1;
                end if;
                --
                if s_gen_state = gen_write and s_wr_s2m(0).ready = '1' and s_gen_cnt = 0 then
                    s_pend <= '0';
                end if;
            end if;
        end if;
    end process proc_gen_timer;

    proc_gen_fsm : process(all)
        variable v_len  : natural range 1 to c_tx_max_payload;
        variable v_need : natural;
    begin
        if i_rst = '1' then
            s_gen_state <= gen_idle;
            s_gen_cnt   <= 0;
            s_gen_len   <= 16;
            s_gen_total <= 5;
            s_gen_ts    <= (others => '0');
            s_tx_cnt    <= (others => '0');
        elsif rising_edge(i_clk) then
            if s_clr = '1' then
                s_tx_cnt <= (others => '0');
            end if;
            --
            case s_gen_state is
                when gen_idle =>
                    s_gen_cnt <= 0;
                    -- payload length 1 .. 1472
                    if unsigned(i_tx_len) = 0 then
                        v_len := 1;
                    elsif unsigned(i_tx_len) > c_tx_max_payload then
                        v_len := c_tx_max_payload;
                    else
                        v_len := to_integer(unsigned(i_tx_len));
                    end if;
                    v_need := 4 + (v_len + 3) / 4;
                    if s_pend = '1' and to_integer(s_wr_s2m(0).free_dwords) >= v_need then
                        s_gen_len   <= v_len;
                        s_gen_total <= v_need;
                        s_gen_ts    <= i_timestamp;
                        s_gen_state <= gen_write;
                    end if;
                when gen_write =>
                    if s_wr_s2m(0).ready = '1' then
                        if s_gen_cnt = s_gen_total - 1 then
                            s_gen_state <= gen_idle;
                            s_gen_cnt   <= 0;
                            s_tx_cnt    <= s_tx_cnt + 1;
                        else
                            s_gen_cnt <= s_gen_cnt + 1;
                        end if;
                    end if;
            end case;
        end if;
    end process proc_gen_fsm;

    proc_gen_data : process(all)
    begin
        s_gen_m2s.valid <= '0';
        s_gen_m2s.data  <= (others => '0');
        if s_gen_state = gen_write then
            s_gen_m2s.valid <= '1';
            case s_gen_cnt is
                when 0 =>
                    s_gen_m2s.data <= s_gen_ts(31 downto 0);
                when 1 =>
                    s_gen_m2s.data <= s_gen_ts(63 downto 32);
                when 2 =>
                    s_gen_m2s.data <= c_iface_id;
                when 3 =>
                    s_gen_m2s.data <= c_vendor_type & "00000" & std_logic_vector(to_unsigned(s_gen_len, 11));
                when others =>
                    s_gen_m2s.data <= f_payload_dword(s_gen_cnt - 4, s_tx_cnt, s_gen_len);
            end case;
        end if;
    end process proc_gen_data;

    ---------------------------------------------------------------------------
    -- Sink and echo: read the received records
    -- At the start of a record the mode is fixed: echo (i_echo_ena and space for the longest record in the
    -- Tx record FIFO) or drain. With echo enabled and no space the Rx record FIFO waits.
    ---------------------------------------------------------------------------
    -- The condition is registered: free_dwords comes from the usedw adders of the record FIFO and would otherwise
    -- run through the arbiter into its record counter in one clock. The value is one clock old; if the
    -- space is gone by then, the Tx record FIFO simply stalls (ready), nothing is lost.
    proc_echo_go : process(all)
    begin
        if i_rst = '1' then
            s_echo_go <= '0';
        elsif rising_edge(i_clk) then
            if i_echo_ena = '1' and to_integer(s_wr_s2m(1).free_dwords) >= c_max_dwords then
                s_echo_go <= '1';
            else
                s_echo_go <= '0';
            end if;
        end if;
    end process proc_echo_go;

    proc_rx_comb : process(all)
        variable v_echo : std_logic;
    begin
        if s_r_cnt = 0 then
            v_echo := s_echo_go;
        else
            v_echo := s_rec_echo;
        end if;
        --
        s_echo_m2s.valid  <= '0';
        s_echo_m2s.data   <= s_fifo_rx_m2s.data;
        s_fifo_rx_s2m.ready <= '0';
        --
        if s_r_cnt = 3 then
            s_echo_m2s.data(15 downto 11) <= (others => '0');   -- Rx flag RELATIVE has no Tx meaning
        end if;
        --
        if v_echo = '1' then
            s_echo_m2s.valid    <= s_fifo_rx_m2s.valid;
            s_fifo_rx_s2m.ready <= s_wr_s2m(1).ready;
        elsif s_r_cnt /= 0 or i_echo_ena = '0' then
            s_fifo_rx_s2m.ready <= '1';
        end if;
    end process proc_rx_comb;

    proc_rx_fsm : process(all)
        variable v_xfer : boolean;
    begin
        if i_rst = '1' then
            s_r_cnt     <= 0;
            s_r_total   <= 4;
            s_rec_echo  <= '0';
            s_rx_cnt    <= (others => '0');
            s_rx_first  <= (others => '0');
        elsif rising_edge(i_clk) then
            if s_clr = '1' then
                s_rx_cnt <= (others => '0');
            end if;
            --
            v_xfer := s_fifo_rx_m2s.valid = '1' and s_fifo_rx_s2m.ready = '1';
            if v_xfer then
                if s_r_cnt = 0 then
                    s_rec_echo <= s_echo_go;
                end if;
                --
                if s_r_cnt = 3 then
                    s_r_total <= f_rec_total_dwords(s_fifo_rx_m2s.data);
                end if;
                --
                if s_r_cnt = 4 then
                    s_rx_first <= s_fifo_rx_m2s.data;
                end if;
                --
                if (s_r_cnt = 3 and f_rec_total_dwords(s_fifo_rx_m2s.data) = 4)
                   or (s_r_cnt > 3 and s_r_cnt = s_r_total - 1) then
                    s_r_cnt  <= 0;
                    s_rx_cnt <= s_rx_cnt + 1;
                else
                    s_r_cnt <= s_r_cnt + 1;
                end if;
            end if;
        end if;
    end process proc_rx_fsm;

    asg_tx_count : o_tx_count <= std_logic_vector(s_tx_cnt);
    asg_rx_count : o_rx_count <= std_logic_vector(s_rx_cnt);
    asg_rx_first : o_rx_first <= s_rx_first;

    ---------------------------------------------------------------------------
    -- LEDs
    ---------------------------------------------------------------------------
    led_rx_inst : entity work.eth_cmp_led
        generic map (
            g_clk_freq_hz => g_us_cycles * 1_000_000)
        port map (
            i_clk   => i_clk,
            i_rst   => i_rst,
            i_event => s_ev_rx,
            o_led   => o_led_rx);

    led_tx_inst : entity work.eth_cmp_led
        generic map (
            g_clk_freq_hz => g_us_cycles * 1_000_000)
        port map (
            i_clk   => i_clk,
            i_rst   => i_rst,
            i_event => s_ev_tx,
            o_led   => o_led_tx);

    led_err_inst : entity work.eth_cmp_led
        generic map (
            g_clk_freq_hz => g_us_cycles * 1_000_000)
        port map (
            i_clk   => i_clk,
            i_rst   => i_rst,
            i_event => s_ev_err,
            o_led   => o_led_err);

end architecture rtl;
