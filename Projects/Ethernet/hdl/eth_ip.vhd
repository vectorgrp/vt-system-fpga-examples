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

-- eth_ip.vhd
-- IP layer (ARP, IPv4, ICMP echo) between eth_mac and a client (e.g. eth_udp).
-- One byte per clock in the Ethernet clock domain (125 MHz). Interfaces: README.md, section 'Interfaces between the layers'.
-- Behavior like the former udp_ki_rx/udp_ki_tx (ARP reply, ping reply, IPv4 header), just without UDP.
--
--   * Receive (from the MAC, i_rx_*): EtherType ARP (0x0806) and IPv4 (0x0800) are evaluated,
--     everything else is ignored. The MAC delivers the payload area including padding.
--     - ARP: request (opcode 1) with target IP = own IP, hardware Ethernet/IPv4, destination MAC of the
--       frame = own MAC or broadcast, at least 28 bytes -> ARP reply to the sender MAC
--       from the ARP packet (as today). ARP replies to the own IP are only learned.
--     - IPv4: checked are version/IHL = 0x45 (no options), header checksum,
--       total length 28 .. g_mtu, destination IP = own IP or 255.255.255.255, destination MAC of the frame =
--       own MAC or broadcast. Fragments (MF = 1 or fragment offset /= 0) are discarded
--       and counted (o_frag_drop, o_frag_drop_cnt). The DF bit is allowed.
--     - ICMP echo request (type 8, code 0) to the own IP: answered internally and not
--       passed on to the client. The ICMP data from byte 4 (identifier, sequence number, data)
--       end up in the frame RAM; the ICMP checksum of the reply is computed incrementally, as today, from the
--       received one (RFC 1624), the received ICMP checksum is not checked.
--     - All other valid IPv4 packets go to the client (o_rx_*): payload area without
--       IP header, truncated to the IP total length (padding removed). o_rx_meta (MAC meta,
--       source/destination IP, protocol) is stable from the first o_rx_valid until o_rx_last. The client
--       filters by o_rx_meta.protocol itself. No ready: the client must keep up.
--       The decision (header valid, no echo request) is made after the second payload byte;
--       the stream therefore runs 2 bytes behind the input. The last byte is output with
--       o_rx_last only once the MAC has reported its last; o_rx_error = '1' if the
--       MAC reports the packet as faulty (FCS, rx_er, oversize) or the frame ends before the end
--       of the IP packet. Packets with an invalid header do not appear at all.
--     - Replies (ARP, ping) and events are triggered only after the error-free frame end
--       (as today).
--   * Peer cache (one entry IP -> MAC, o_peer_*): learned from every error-free received,
--     valid ARP packet to the own IP (sender MAC/IP from the ARP packet) and every valid,
--     non-fragmented IPv4 packet (source MAC of the frame, source IP), including echo requests.
--     If i_peer_ip /= 0, it learns only from packets whose sender IP is i_peer_ip: packets from other
--     hosts then do not overwrite the entry (the cache holds only the MAC of this one IP and
--     updates it if a packet with a different MAC arrives from there). ARP replies and events
--     (o_arp_req, o_icmp_req) are unaffected by this. i_peer_ip = 0: any sender, as before.
--   * Transmit: three sources, priority ARP reply > ICMP echo reply > client send job (as today).
--     Selection happens only when the MAC can accept a job (i_mac_tx_req_ready = '1');
--     a reply therefore waits until the MAC is free, and overtakes a client send job that has not
--     yet been accepted.
--     - Client send job: i_tx_req_valid/o_tx_req_ready with i_tx_req_meta (destination IP, protocol,
--       destination MAC, switch use_dst_mac) and i_tx_req_len (payload bytes, 1 .. g_mtu - 20). Other
--       lengths are rejected with a pulse on o_tx_req_reject (nothing is sent).
--       Destination MAC: if i_tx_req_meta.use_dst_mac = '1', i_tx_req_meta.dst_mac (the peer cache is
--       bypassed, e.g. for the stored MAC of the last UDP sender); otherwise o_peer_mac if
--       o_peer_valid = '1' and the destination IP matches the peer, otherwise broadcast FF:FF:FF:FF:FF:FF
--       (no ARP request, as today). The layer computes the IP header (total length = len + 20,
--       ID counter, DF, TTL 64, checksum) before the first byte, presents the job to the MAC,
--       sends the 20 header bytes and then passes the client bytes through
--       (o_mac_tx_* = i_tx_*, o_tx_ready = i_mac_tx_ready).
--     - Contract for the client (as at the MAC): from the first o_tx_ready on, it must supply a byte in every clock with
--       o_tx_ready = '1' (i_tx_valid = '1'), with i_tx_last exactly on the
--       i_tx_req_len-th byte. i_tx_valid must not depend on o_tx_ready (o_tx_ready is
--       combinatorially dependent on i_mac_tx_ready). If a byte is missing or i_tx_last does not fit, the
--       MAC aborts the frame; the layer reports o_tx_underrun and is free again, the client must
--       discard the rest.
--     - Towards the MAC the layer adheres to the same contract: o_mac_tx_valid does not depend
--       on i_mac_tx_ready, header and RAM bytes are available without a gap.
--     - IP header when sending as in the former udp_ki_tx: 45 00, length, ID (counter, +1 per ICMP and
--       client packet, start 0), 40 00 (DF), TTL 64, protocol, checksum, own IP, destination IP.
--   * o_buf_lock: The frame RAM for ICMP holds the data of an echo request until the reply is
--     sent. While a ping reply is pending or being sent, o_buf_lock = '1'.
--     A frame at whose start o_buf_lock = '1' is not written to the RAM; an
--     echo request in it is not answered (as today: pings that arrive while a reply is
--     pending are lost). o_buf_lock is only a status output.
--   * Events (1-clock pulses after the frame end): o_arp_req (ARP request to the own IP),
--     o_icmp_req (echo request is being answered); o_src_mac/o_src_ip (sender) are valid with the pulse.
--     o_frag_drop per discarded fragment, o_frag_drop_cnt counts saturating.
--     For today's UDP destination (last UDP sender) the application no longer needs these events:
--     it comes from o_rx_meta (src_ip, eth.src_mac) or the meta data of eth_udp.
--   * Own IP: i_my_ip (quasi-static, Ethernet clock), 0.0.0.0 -> g_my_ip. Own MAC: i_my_mac
--     (= o_my_mac of eth_mac).
--   * g_mtu: maximum IP total length (default 1500, jumbo up to 9000). Derived from it:
--     frame RAM for ICMP with g_mtu - 24 bytes (echo requests up to total length g_mtu, i.e. up to
--     g_mtu - 28 bytes of ping data), maximum client length g_mtu - 20. g_mtu of eth_mac must be
--     at least that large.
-- One clock (i_clk), asynchronous reset i_rst (already synchronized to i_clk). No CDC.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_ip is
    generic (
        g_my_ip : std_logic_vector(31 downto 0) := x"C0A86426";  -- 192.168.100.38, if i_my_ip = 0
        g_mtu   : positive                      := c_default_mtu  -- maximum IP total length (68 .. 9000)
    );
    port (
        i_clk              : in  std_logic;
        i_rst              : in  std_logic;
        -- Configuration
        i_my_ip            : in  std_logic_vector(31 downto 0);   -- 0.0.0.0 -> g_my_ip
        i_my_mac           : in  std_logic_vector(47 downto 0);   -- o_my_mac of eth_mac
        i_peer_ip          : in  std_logic_vector(31 downto 0) := (others => '0');
                                                                  -- /= 0: peer cache learns only from this IP
        -- Rx from the MAC (sink, no ready)
        i_rx_data          : in  t_byte;
        i_rx_valid         : in  std_logic;
        i_rx_last          : in  std_logic;
        i_rx_error         : in  std_logic;
        i_rx_meta          : in  t_eth_meta;
        -- Rx to the client (source, no ready): IP payload area
        o_rx_data          : out t_byte    := (others => '0');
        o_rx_valid         : out std_logic := '0';
        o_rx_last          : out std_logic := '0';
        o_rx_error         : out std_logic := '0';
        o_rx_meta          : out t_ip_meta := (eth      => (dst_mac   => (others => '0'),
                                                            src_mac   => (others => '0'),
                                                            ethertype => (others => '0')),
                                               src_ip   => (others => '0'),
                                               dst_ip   => (others => '0'),
                                               protocol => (others => '0'));
        -- Tx from the client: send job
        i_tx_req_valid     : in  std_logic;
        o_tx_req_ready     : out std_logic;
        i_tx_req_meta      : in  t_ip_tx_meta;
        i_tx_req_len       : in  std_logic_vector(15 downto 0);   -- payload bytes of the IP packet
        -- Tx from the client: data
        i_tx_data          : in  t_byte;
        i_tx_valid         : in  std_logic;
        i_tx_last          : in  std_logic;
        o_tx_ready         : out std_logic;
        -- Tx to the MAC: send job
        o_mac_tx_req_valid : out std_logic                     := '0';
        i_mac_tx_req_ready : in  std_logic;
        o_mac_tx_req_meta  : out t_eth_tx_meta                 := (dst_mac   => (others => '0'),
                                                                   ethertype => (others => '0'));
        o_mac_tx_req_len   : out std_logic_vector(15 downto 0) := (others => '0');
        -- Tx to the MAC: data
        o_mac_tx_data      : out t_byte;
        o_mac_tx_valid     : out std_logic;
        o_mac_tx_last      : out std_logic;
        i_mac_tx_ready     : in  std_logic;
        -- Peer cache (one entry)
        o_peer_valid       : out std_logic;
        o_peer_ip          : out std_logic_vector(31 downto 0);
        o_peer_mac         : out std_logic_vector(47 downto 0);
        -- Events (1-clock pulses), o_src_* valid with o_arp_req / o_icmp_req
        o_arp_req          : out std_logic;
        o_icmp_req         : out std_logic;
        o_src_mac          : out std_logic_vector(47 downto 0);
        o_src_ip           : out std_logic_vector(31 downto 0);
        o_frag_drop        : out std_logic                     := '0';
        o_frag_drop_cnt    : out std_logic_vector(15 downto 0);
        o_tx_req_reject    : out std_logic                     := '0';
        o_tx_underrun      : out std_logic                     := '0';
        -- Status: frame RAM for ICMP in use
        o_buf_lock         : out std_logic
    );
end entity eth_ip;

architecture rtl of eth_ip is

    constant c_bcast_mac : std_logic_vector(47 downto 0) := x"FFFFFFFFFFFF";
    constant c_bcast_ip  : std_logic_vector(31 downto 0) := x"FFFFFFFF";
    constant c_ip_hdr    : natural := 20;              -- IPv4 header without options
    constant c_icmp_hdr  : natural := 24;              -- IPv4 header + ICMP type/code/checksum
    constant c_min_tot   : natural := 28;              -- smallest accepted IP total length
    constant c_ram_depth : natural := g_mtu - c_icmp_hdr;  -- ICMP data from ICMP byte 4
    constant c_rx_n_max  : natural := g_mtu + 1;       -- saturation of the Rx byte counter

    -- One's complement folding of a 17-bit sum (add the carry back again). Written as a
    -- selection: "s(15 downto 0) + s(16)" directly after an addition is combined by Quartus into an
    -- adder with end-around carry and reported as a combinational loop.
    function f_oc_fold(s : unsigned(16 downto 0)) return unsigned is
    begin
        if s(16) = '1' then
            return s(15 downto 0) + 1;
        end if;
        return s(15 downto 0);
    end function f_oc_fold;

    ---------------------------------------------------------------------------
    -- own IP
    ---------------------------------------------------------------------------
    signal s_my_ip : std_logic_vector(31 downto 0) := g_my_ip;

    ---------------------------------------------------------------------------
    -- Receive
    ---------------------------------------------------------------------------
    type t_rx_kind is (K_NONE, K_ARP, K_IP);
    signal s_rx_kind    : t_rx_kind                         := K_NONE;
    signal s_rx_n       : natural range 0 to c_rx_n_max     := 0;   -- index of the next payload byte
    signal s_rx_len     : natural range 0 to c_rx_n_max + 1 := 0;   -- payload bytes of the frame (after last)
    signal s_rx_hdr     : t_byte_array(0 to 27)             := (others => (others => '0'));
    signal s_rx_prev    : t_byte                            := (others => '0');
    signal s_rx_acc     : unsigned(19 downto 0)             := (others => '0');  -- header checksum
    signal s_rx_dst_mac : std_logic_vector(47 downto 0)     := (others => '0');
    signal s_rx_src_mac : std_logic_vector(47 downto 0)     := (others => '0');
    signal s_rx_type    : std_logic_vector(15 downto 0)     := (others => '0');
    signal s_rx_hdr_ok  : std_logic                         := '0';  -- IPv4 header valid and addressed to us
    signal s_rx_frag    : std_logic                         := '0';  -- fragment
    signal s_rx_echo    : std_logic                         := '0';  -- echo request to the own IP
    signal s_rx_fwd     : std_logic                         := '0';  -- pass on to the client
    signal s_rx_buf_ok  : std_logic                         := '0';  -- frame RAM was free at frame start
    signal s_rx_d0      : t_byte                            := (others => '0');  -- youngest byte
    signal s_rx_d1      : t_byte                            := (others => '0');  -- older byte
    signal s_rx_drain   : natural range 0 to 2              := 0;    -- 1: output d1, 2: d0 with last
    signal s_rx_mac_end : std_logic                         := '0';  -- MAC last of the frame seen
    signal s_rx_mac_err : std_logic                         := '0';
    signal s_rx_eval    : std_logic                         := '0';  -- clock after the MAC last

    -- Events from receive to transmit
    signal s_arp_evt    : std_logic                         := '0';
    signal s_icmp_evt   : std_logic                         := '0';
    signal s_evt_mac    : std_logic_vector(47 downto 0)     := (others => '0');
    signal s_evt_ip     : std_logic_vector(31 downto 0)     := (others => '0');
    signal s_evt_len    : std_logic_vector(15 downto 0)     := (others => '0');
    signal s_evt_cs     : std_logic_vector(15 downto 0)     := (others => '0');
    signal s_frag_cnt   : unsigned(15 downto 0)             := (others => '0');

    -- Peer cache
    signal s_peer_valid : std_logic                         := '0';
    signal s_peer_ip    : std_logic_vector(31 downto 0)     := (others => '0');
    signal s_peer_mac   : std_logic_vector(47 downto 0)     := (others => '0');

    ---------------------------------------------------------------------------
    -- Frame RAM (ICMP data), simple dual port, synchronous read -> M10K
    ---------------------------------------------------------------------------
    type t_ram is array (0 to c_ram_depth - 1) of t_byte;
    signal s_ram       : t_ram;
    signal s_ram_we    : std_logic                          := '0';
    signal s_ram_waddr : natural range 0 to c_ram_depth - 1 := 0;
    signal s_ram_wdata : t_byte                             := (others => '0');
    signal s_ram_raddr : natural range 0 to c_ram_depth - 1;
    signal s_ram_q     : t_byte                             := (others => '0');

    ---------------------------------------------------------------------------
    -- Transmit
    ---------------------------------------------------------------------------
    type t_tx_state is (TX_IDLE, TX_CSUM, TX_REQ, TX_HDR, TX_RAM, TX_CLIENT);
    type t_tx_kind is (K_TX_ARP, K_TX_ICMP, K_TX_CLIENT);
    signal s_tx_state    : t_tx_state                    := TX_IDLE;
    signal s_tx_kind     : t_tx_kind                     := K_TX_ARP;
    signal s_tx_hdr      : t_byte_array(0 to 27)         := (others => (others => '0'));  -- shifts out
    signal s_tx_hdr_last : natural range 0 to 27         := 0;      -- index of the last header byte
    signal s_tx_len      : natural range 0 to g_mtu      := 0;      -- length of the packet (MAC payload bytes)
    signal s_tx_p        : natural range 0 to g_mtu      := 0;      -- index of the current byte
    signal s_tx_cl_n     : natural range 0 to g_mtu      := 0;      -- index of the client byte
    signal s_tx_cl_last  : natural range 0 to g_mtu      := 0;      -- index of the last client byte
    signal s_tx_k        : natural range 0 to 15         := 0;
    signal s_tx_acc      : unsigned(19 downto 0)         := (others => '0');
    signal s_ip_id       : unsigned(15 downto 0)         := (others => '0');
    -- pending replies
    signal s_arp_pend    : std_logic                     := '0';
    signal s_arp_mac     : std_logic_vector(47 downto 0) := (others => '0');
    signal s_arp_ip      : std_logic_vector(31 downto 0) := (others => '0');
    signal s_icmp_pend   : std_logic                     := '0';
    signal s_icmp_mac    : std_logic_vector(47 downto 0) := (others => '0');
    signal s_icmp_ip     : std_logic_vector(31 downto 0) := (others => '0');
    signal s_icmp_len    : std_logic_vector(15 downto 0) := (others => '0');
    signal s_icmp_cs     : std_logic_vector(15 downto 0) := (others => '0');
    signal s_cur_icmp    : std_logic                     := '0';    -- ping reply is being sent

begin

    chk_mtu : assert g_mtu >= 68 and g_mtu <= 9000
        report "eth_ip: g_mtu muss zwischen 68 und 9000 liegen" severity failure;

    ---------------------------------------------------------------------------
    -- Own IP: i_my_ip, g_my_ip if 0.0.0.0
    ---------------------------------------------------------------------------
    proc_ip_sel : process(all)
    begin
        if rising_edge(i_clk) then
            if i_my_ip = x"00000000" then
                s_my_ip <= g_my_ip;
            else
                s_my_ip <= i_my_ip;
            end if;
        end if;
    end process proc_ip_sel;

    ---------------------------------------------------------------------------
    -- Receive
    ---------------------------------------------------------------------------
    proc_rx : process(all)
        variable v_n      : natural range 0 to c_rx_n_max;
        variable v_tot    : natural range 0 to 65535;
        variable v_s17    : unsigned(16 downto 0);
        variable v_sum    : unsigned(15 downto 0);
        variable v_dst_ip : std_logic_vector(31 downto 0);
        variable v_mac_ok : boolean;
        variable v_hdr_ok : boolean;
        variable v_echo   : boolean;
        variable v_good   : boolean;
    begin
        if i_rst = '1' then
            s_rx_kind    <= K_NONE;
            s_rx_n       <= 0;
            s_rx_hdr_ok  <= '0';
            s_rx_frag    <= '0';
            s_rx_echo    <= '0';
            s_rx_fwd     <= '0';
            s_rx_drain   <= 0;
            s_rx_mac_end <= '0';
            s_rx_mac_err <= '0';
            s_rx_eval    <= '0';
            s_ram_we     <= '0';
            s_arp_evt    <= '0';
            s_icmp_evt   <= '0';
            s_frag_cnt   <= (others => '0');
            s_peer_valid <= '0';
            o_rx_valid   <= '0';
            o_rx_last    <= '0';
            o_rx_error   <= '0';
            o_frag_drop  <= '0';
        elsif rising_edge(i_clk) then
            o_rx_valid  <= '0';
            o_rx_last   <= '0';
            o_rx_error  <= '0';
            o_frag_drop <= '0';
            s_ram_we    <= '0';
            s_rx_eval   <= '0';
            s_arp_evt   <= '0';
            s_icmp_evt  <= '0';
            --
            -- Run-out after the last IP byte: d1 immediately, d0 with last after the MAC last
            if s_rx_drain = 1 then
                o_rx_data  <= s_rx_d1;
                o_rx_valid <= '1';
                s_rx_drain <= 2;
            elsif s_rx_drain = 2 and s_rx_mac_end = '1' then
                o_rx_data  <= s_rx_d0;
                o_rx_valid <= '1';
                o_rx_last  <= '1';
                o_rx_error <= s_rx_mac_err;
                s_rx_drain <= 0;
            end if;
            --
            if i_rx_valid = '1' then
                v_n   := s_rx_n;
                v_tot := to_integer(unsigned(std_logic_vector'(s_rx_hdr(2) & s_rx_hdr(3))));
                --
                -- Frame start: store MAC meta, clear state
                if v_n = 0 then
                    s_rx_dst_mac <= i_rx_meta.dst_mac;
                    s_rx_src_mac <= i_rx_meta.src_mac;
                    s_rx_type    <= i_rx_meta.ethertype;
                    if i_rx_meta.ethertype = c_ethertype_arp then
                        s_rx_kind <= K_ARP;
                    elsif i_rx_meta.ethertype = c_ethertype_ipv4 then
                        s_rx_kind <= K_IP;
                    else
                        s_rx_kind <= K_NONE;
                    end if;
                    s_rx_buf_ok  <= not (s_icmp_pend or s_cur_icmp);
                    s_rx_acc     <= (others => '0');
                    s_rx_hdr_ok  <= '0';
                    s_rx_frag    <= '0';
                    s_rx_echo    <= '0';
                    s_rx_fwd     <= '0';
                    s_rx_mac_end <= '0';
                end if;
                --
                -- Header bytes (ARP: 28 bytes, IPv4: 20 bytes header + 4 bytes ICMP header)
                if v_n < 28 then
                    s_rx_hdr(v_n) <= i_rx_data;
                end if;
                --
                -- IPv4 header checksum over bytes 0 .. 19
                if v_n mod 2 = 1 and v_n < c_ip_hdr then
                    s_rx_acc <= s_rx_acc + unsigned(std_logic_vector'(s_rx_prev & i_rx_data));
                end if;
                s_rx_prev <= i_rx_data;
                --
                if s_rx_kind = K_IP then
                    -- Header complete: check (fragment separately, is counted)
                    if v_n = c_ip_hdr then
                        v_s17    := resize(s_rx_acc(15 downto 0), 17) + resize(s_rx_acc(19 downto 16), 17);
                        v_sum    := f_oc_fold(v_s17);
                        v_dst_ip := s_rx_hdr(16) & s_rx_hdr(17) & s_rx_hdr(18) & s_rx_hdr(19);
                        v_mac_ok := s_rx_dst_mac = i_my_mac or s_rx_dst_mac = c_bcast_mac;
                        v_hdr_ok := s_rx_hdr(0) = x"45" and v_sum = x"FFFF" and v_mac_ok
                                    and v_tot >= c_min_tot and v_tot <= g_mtu
                                    and (v_dst_ip = s_my_ip or v_dst_ip = c_bcast_ip);
                        if v_hdr_ok then
                            s_rx_hdr_ok <= '1';
                        end if;
                        if (s_rx_hdr(6) and x"3F") /= x"00" or s_rx_hdr(7) /= x"00" then
                            s_rx_frag <= '1';
                        end if;
                    end if;
                    --
                    -- second payload byte: echo request to us? Otherwise pass on to the client
                    if v_n = c_ip_hdr + 1 then
                        v_dst_ip := s_rx_hdr(16) & s_rx_hdr(17) & s_rx_hdr(18) & s_rx_hdr(19);
                        v_echo   := s_rx_hdr(9) = c_ip_proto_icmp and v_dst_ip = s_my_ip
                                    and s_rx_hdr(20) = x"08" and i_rx_data = x"00";
                        if v_echo then
                            s_rx_echo <= '1';
                        end if;
                        if s_rx_hdr_ok = '1' and s_rx_frag = '0' and not v_echo then
                            s_rx_fwd                <= '1';
                            o_rx_meta.eth.dst_mac   <= s_rx_dst_mac;
                            o_rx_meta.eth.src_mac   <= s_rx_src_mac;
                            o_rx_meta.eth.ethertype <= s_rx_type;
                            o_rx_meta.src_ip        <= s_rx_hdr(12) & s_rx_hdr(13) & s_rx_hdr(14) & s_rx_hdr(15);
                            o_rx_meta.dst_ip        <= v_dst_ip;
                            o_rx_meta.protocol      <= s_rx_hdr(9);
                        end if;
                    end if;
                    --
                    -- Payload area (up to the IP total length) runs 2 bytes delayed to the client
                    if v_n >= c_ip_hdr and v_n < v_tot then
                        s_rx_d1 <= s_rx_d0;
                        s_rx_d0 <= i_rx_data;
                        if v_n >= c_ip_hdr + 2 and s_rx_fwd = '1' then
                            o_rx_data  <= s_rx_d1;
                            o_rx_valid <= '1';
                            if i_rx_last = '1' and v_n /= v_tot - 1 then
                                -- Frame ends before the end of the IP packet
                                o_rx_last  <= '1';
                                o_rx_error <= '1';
                            end if;
                        end if;
                        if v_n = v_tot - 1 and s_rx_fwd = '1' then
                            s_rx_drain <= 1;
                        end if;
                    end if;
                    --
                    -- ICMP data from ICMP byte 4 into the frame RAM (only if it is free)
                    if s_rx_buf_ok = '1' and v_n >= c_icmp_hdr and v_n < c_icmp_hdr + c_ram_depth then
                        s_ram_we    <= '1';
                        s_ram_waddr <= v_n - c_icmp_hdr;
                        s_ram_wdata <= i_rx_data;
                    end if;
                end if;
                --
                if i_rx_last = '1' then
                    s_rx_n       <= 0;
                    s_rx_len     <= v_n + 1;
                    s_rx_mac_end <= '1';
                    s_rx_mac_err <= i_rx_error;
                    s_rx_eval    <= '1';
                elsif v_n < c_rx_n_max then
                    s_rx_n <= v_n + 1;
                end if;
            end if;
            --
            -- Evaluation in the clock after the frame end: replies, events, peer cache, fragments
            if s_rx_eval = '1' then
                v_good   := s_rx_mac_err = '0';
                v_mac_ok := s_rx_dst_mac = i_my_mac or s_rx_dst_mac = c_bcast_mac;
                v_tot    := to_integer(unsigned(std_logic_vector'(s_rx_hdr(2) & s_rx_hdr(3))));
                --
                -- ARP (Ethernet/IPv4) to the own IP: answer request, learn request and reply
                if s_rx_kind = K_ARP and v_good and v_mac_ok and s_rx_len >= 28
                   and (s_rx_hdr(0) & s_rx_hdr(1) & s_rx_hdr(2) & s_rx_hdr(3)) = x"00010800"
                   and (s_rx_hdr(4) & s_rx_hdr(5) & s_rx_hdr(6)) = x"060400"
                   and (s_rx_hdr(7) = x"01" or s_rx_hdr(7) = x"02")
                   and (s_rx_hdr(24) & s_rx_hdr(25) & s_rx_hdr(26) & s_rx_hdr(27)) = s_my_ip then
                    -- Peer cache: if i_peer_ip /= 0, learn only if the sender has this IP
                    if i_peer_ip = x"00000000"
                       or (s_rx_hdr(14) & s_rx_hdr(15) & s_rx_hdr(16) & s_rx_hdr(17)) = i_peer_ip then
                        s_peer_valid <= '1';
                        s_peer_mac   <= s_rx_hdr(8) & s_rx_hdr(9) & s_rx_hdr(10) & s_rx_hdr(11) & s_rx_hdr(12)
                                        & s_rx_hdr(13);
                        s_peer_ip    <= s_rx_hdr(14) & s_rx_hdr(15) & s_rx_hdr(16) & s_rx_hdr(17);
                    end if;
                    if s_rx_hdr(7) = x"01" then
                        s_arp_evt <= '1';
                        s_evt_mac <= s_rx_hdr(8) & s_rx_hdr(9) & s_rx_hdr(10) & s_rx_hdr(11) & s_rx_hdr(12)
                                     & s_rx_hdr(13);
                        s_evt_ip  <= s_rx_hdr(14) & s_rx_hdr(15) & s_rx_hdr(16) & s_rx_hdr(17);
                    end if;
                end if;
                --
                -- IPv4 with valid header, completely received
                if s_rx_kind = K_IP and v_good and s_rx_hdr_ok = '1' then
                    if s_rx_frag = '1' then
                        o_frag_drop <= '1';
                        if s_frag_cnt /= x"FFFF" then
                            s_frag_cnt <= s_frag_cnt + 1;
                        end if;
                    elsif s_rx_len >= v_tot then
                        if i_peer_ip = x"00000000"
                           or (s_rx_hdr(12) & s_rx_hdr(13) & s_rx_hdr(14) & s_rx_hdr(15)) = i_peer_ip then
                            s_peer_valid <= '1';
                            s_peer_mac   <= s_rx_src_mac;
                            s_peer_ip    <= s_rx_hdr(12) & s_rx_hdr(13) & s_rx_hdr(14) & s_rx_hdr(15);
                        end if;
                        if s_rx_echo = '1' and s_rx_buf_ok = '1' then
                            s_icmp_evt <= '1';
                            s_evt_mac  <= s_rx_src_mac;
                            s_evt_ip   <= s_rx_hdr(12) & s_rx_hdr(13) & s_rx_hdr(14) & s_rx_hdr(15);
                            s_evt_len  <= s_rx_hdr(2) & s_rx_hdr(3);
                            s_evt_cs   <= s_rx_hdr(22) & s_rx_hdr(23);
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process proc_rx;

    asg_arp_req    : o_arp_req       <= s_arp_evt;
    asg_icmp_req   : o_icmp_req      <= s_icmp_evt;
    asg_src_mac    : o_src_mac       <= s_evt_mac;
    asg_src_ip     : o_src_ip        <= s_evt_ip;
    asg_frag_cnt   : o_frag_drop_cnt <= std_logic_vector(s_frag_cnt);
    asg_peer_valid : o_peer_valid    <= s_peer_valid;
    asg_peer_ip    : o_peer_ip       <= s_peer_ip;
    asg_peer_mac   : o_peer_mac      <= s_peer_mac;
    asg_buf_lock   : o_buf_lock      <= s_icmp_pend or s_cur_icmp;

    ---------------------------------------------------------------------------
    -- Frame RAM
    ---------------------------------------------------------------------------
    proc_ram : process(all)
    begin
        if rising_edge(i_clk) then
            if s_ram_we = '1' then
                s_ram(s_ram_waddr) <= s_ram_wdata;
            end if;
            s_ram_q <= s_ram(s_ram_raddr);
        end if;
    end process proc_ram;

    -- 1 clock read latency: apply the address of the byte that will be sent in the next clock
    -- (the one after next if the MAC takes the current byte in this clock)
    proc_ram_raddr : process(all)
        variable v_p : natural range 0 to g_mtu + 1;
    begin
        v_p := s_tx_p;
        if (s_tx_state = TX_HDR or s_tx_state = TX_RAM) and i_mac_tx_ready = '1' then
            v_p := s_tx_p + 1;
        end if;
        if v_p < c_icmp_hdr then
            s_ram_raddr <= 0;
        else
            s_ram_raddr <= f_min(v_p - c_icmp_hdr, c_ram_depth - 1);
        end if;
    end process proc_ram_raddr;

    ---------------------------------------------------------------------------
    -- Transmit
    ---------------------------------------------------------------------------
    -- Client send job only if the MAC is free and no reply is pending
    asg_tx_req_ready : o_tx_req_ready <= '1' when s_tx_state = TX_IDLE and i_mac_tx_req_ready = '1'
                                                  and s_arp_pend = '0' and s_icmp_pend = '0' else '0';

    asg_tx_ready : o_tx_ready <= i_mac_tx_ready when s_tx_state = TX_CLIENT else '0';

    -- Data to the MAC: header from the shift register, ICMP data from the RAM, otherwise client
    proc_mac_tx_out : process(all)
    begin
        case s_tx_state is
            when TX_HDR =>
                o_mac_tx_data  <= s_tx_hdr(0);
                o_mac_tx_valid <= '1';
                if s_tx_p = s_tx_len - 1 then
                    o_mac_tx_last <= '1';
                else
                    o_mac_tx_last <= '0';
                end if;
            when TX_RAM =>
                o_mac_tx_data  <= s_ram_q;
                o_mac_tx_valid <= '1';
                if s_tx_p = s_tx_len - 1 then
                    o_mac_tx_last <= '1';
                else
                    o_mac_tx_last <= '0';
                end if;
            when TX_CLIENT =>
                o_mac_tx_data  <= i_tx_data;
                o_mac_tx_valid <= i_tx_valid;
                o_mac_tx_last  <= i_tx_last;
            when others =>
                o_mac_tx_data  <= (others => '0');
                o_mac_tx_valid <= '0';
                o_mac_tx_last  <= '0';
        end case;
    end process proc_mac_tx_out;

    proc_tx : process(all)
        variable v_h   : t_byte_array(0 to 27);
        variable v_len : natural range 0 to 65535;
        variable v_l   : unsigned(15 downto 0);
        variable v_sum : unsigned(15 downto 0);
        variable v_s17 : unsigned(16 downto 0);
    begin
        if i_rst = '1' then
            s_tx_state         <= TX_IDLE;
            s_arp_pend         <= '0';
            s_icmp_pend        <= '0';
            s_cur_icmp         <= '0';
            s_ip_id            <= (others => '0');
            o_mac_tx_req_valid <= '0';
            o_tx_req_reject    <= '0';
            o_tx_underrun      <= '0';
        elsif rising_edge(i_clk) then
            o_tx_req_reject <= '0';
            o_tx_underrun   <= '0';
            --
            case s_tx_state is
                --
                when TX_IDLE =>
                    -- common IPv4 header (as the former udp_ki_tx), length/protocol/destination per source
                    v_h    := (others => (others => '0'));
                    v_h(0) := x"45";
                    v_h(4) := std_logic_vector(s_ip_id(15 downto 8));
                    v_h(5) := std_logic_vector(s_ip_id(7 downto 0));
                    v_h(6) := x"40";                    -- Don't Fragment
                    v_h(8) := x"40";                    -- TTL 64
                    src_ip_loop : for i in 0 to 3 loop
                        v_h(12 + i) := s_my_ip(31 - 8*i downto 24 - 8*i);
                    end loop src_ip_loop;
                    s_tx_acc <= (others => '0');
                    s_tx_k   <= 0;
                    s_tx_p   <= 0;
                    --
                    if i_mac_tx_req_ready = '1' then
                        if s_arp_pend = '1' then
                            -- ARP reply: to the sender MAC/IP of the request
                            s_arp_pend <= '0';
                            v_h        := (others => (others => '0'));
                            v_h(0) := x"00"; v_h(1) := x"01"; v_h(2) := x"08"; v_h(3) := x"00";
                            v_h(4) := x"06"; v_h(5) := x"04"; v_h(6) := x"00"; v_h(7) := x"02";
                            arp_mac_loop : for i in 0 to 5 loop
                                v_h(8 + i)  := i_my_mac(47 - 8*i downto 40 - 8*i);
                                v_h(18 + i) := s_arp_mac(47 - 8*i downto 40 - 8*i);
                            end loop arp_mac_loop;
                            arp_ip_loop : for i in 0 to 3 loop
                                v_h(14 + i) := s_my_ip(31 - 8*i downto 24 - 8*i);
                                v_h(24 + i) := s_arp_ip(31 - 8*i downto 24 - 8*i);
                            end loop arp_ip_loop;
                            s_tx_hdr           <= v_h;
                            s_tx_hdr_last      <= 27;
                            s_tx_len           <= 28;
                            s_tx_kind          <= K_TX_ARP;
                            o_mac_tx_req_meta  <= (dst_mac => s_arp_mac, ethertype => c_ethertype_arp);
                            o_mac_tx_req_len   <= std_logic_vector(to_unsigned(28, 16));
                            o_mac_tx_req_valid <= '1';
                            s_tx_state         <= TX_REQ;
                        --
                        elsif s_icmp_pend = '1' then
                            -- Echo reply: header + ICMP type 0, code 0, adjusted checksum
                            s_icmp_pend <= '0';
                            s_cur_icmp  <= '1';
                            v_h(2)  := s_icmp_len(15 downto 8);
                            v_h(3)  := s_icmp_len(7 downto 0);
                            v_h(9)  := c_ip_proto_icmp;
                            icmp_ip_loop : for i in 0 to 3 loop
                                v_h(16 + i) := s_icmp_ip(31 - 8*i downto 24 - 8*i);
                            end loop icmp_ip_loop;
                            v_h(22) := s_icmp_cs(15 downto 8);
                            v_h(23) := s_icmp_cs(7 downto 0);
                            s_ip_id           <= s_ip_id + 1;
                            s_tx_hdr          <= v_h;
                            s_tx_hdr_last     <= c_icmp_hdr - 1;
                            s_tx_len          <= to_integer(unsigned(s_icmp_len));
                            s_tx_kind         <= K_TX_ICMP;
                            o_mac_tx_req_meta <= (dst_mac => s_icmp_mac, ethertype => c_ethertype_ipv4);
                            o_mac_tx_req_len  <= s_icmp_len;
                            s_tx_state        <= TX_CSUM;
                        --
                        elsif i_tx_req_valid = '1' then
                            -- Client send job (o_tx_req_ready = '1' in this clock)
                            v_len := to_integer(unsigned(i_tx_req_len));
                            if v_len = 0 or v_len > g_mtu - c_ip_hdr then
                                o_tx_req_reject <= '1';
                            else
                                v_l   := to_unsigned(v_len + c_ip_hdr, 16);
                                v_h(2) := std_logic_vector(v_l(15 downto 8));
                                v_h(3) := std_logic_vector(v_l(7 downto 0));
                                v_h(9) := i_tx_req_meta.protocol;
                                cl_ip_loop : for i in 0 to 3 loop
                                    v_h(16 + i) := i_tx_req_meta.dst_ip(31 - 8*i downto 24 - 8*i);
                                end loop cl_ip_loop;
                                -- Destination MAC from the job, otherwise from the peer cache, otherwise broadcast
                                if i_tx_req_meta.use_dst_mac = '1' then
                                    o_mac_tx_req_meta <= (dst_mac   => i_tx_req_meta.dst_mac,
                                                          ethertype => c_ethertype_ipv4);
                                elsif s_peer_valid = '1' and s_peer_ip = i_tx_req_meta.dst_ip then
                                    o_mac_tx_req_meta <= (dst_mac => s_peer_mac, ethertype => c_ethertype_ipv4);
                                else
                                    o_mac_tx_req_meta <= (dst_mac => c_bcast_mac, ethertype => c_ethertype_ipv4);
                                end if;
                                s_ip_id          <= s_ip_id + 1;
                                s_tx_hdr         <= v_h;
                                s_tx_hdr_last    <= c_ip_hdr - 1;
                                s_tx_len         <= v_len + c_ip_hdr;
                                s_tx_cl_last     <= v_len - 1;
                                s_tx_kind        <= K_TX_CLIENT;
                                o_mac_tx_req_len <= std_logic_vector(v_l);
                                s_tx_state       <= TX_CSUM;
                            end if;
                        end if;
                    end if;
                --
                when TX_CSUM =>
                    -- IPv4 header checksum over 10 words, then fold twice (as the former udp_ki_tx)
                    if s_tx_k < 10 then
                        s_tx_acc <= s_tx_acc + unsigned(std_logic_vector'(s_tx_hdr(2 * s_tx_k)
                                                                           & s_tx_hdr(2 * s_tx_k + 1)));
                        s_tx_k   <= s_tx_k + 1;
                    elsif s_tx_k = 10 then
                        s_tx_acc <= resize(s_tx_acc(15 downto 0), 20) + resize(s_tx_acc(19 downto 16), 20);
                        s_tx_k   <= s_tx_k + 1;
                    else
                        v_sum              := s_tx_acc(15 downto 0) + s_tx_acc(16 downto 16);
                        s_tx_hdr(10)       <= not std_logic_vector(v_sum(15 downto 8));
                        s_tx_hdr(11)       <= not std_logic_vector(v_sum(7 downto 0));
                        o_mac_tx_req_valid <= '1';
                        s_tx_state         <= TX_REQ;
                    end if;
                --
                when TX_REQ =>
                    -- Send job to the MAC; accepted when it is ready
                    if i_mac_tx_req_ready = '1' then
                        o_mac_tx_req_valid <= '0';
                        s_tx_p             <= 0;
                        s_tx_state         <= TX_HDR;
                    end if;
                --
                when TX_HDR =>
                    if i_mac_tx_ready = '1' then
                        s_tx_hdr <= s_tx_hdr(1 to 27) & x"00";
                        s_tx_p   <= s_tx_p + 1;
                        if s_tx_p = s_tx_hdr_last then
                            case s_tx_kind is
                                when K_TX_ARP    => s_tx_state <= TX_IDLE;
                                when K_TX_ICMP   => s_tx_state <= TX_RAM;
                                when K_TX_CLIENT =>
                                    s_tx_cl_n  <= 0;
                                    s_tx_state <= TX_CLIENT;
                            end case;
                        end if;
                    end if;
                --
                when TX_RAM =>
                    if i_mac_tx_ready = '1' then
                        if s_tx_p = s_tx_len - 1 then
                            s_cur_icmp <= '0';          -- frame RAM free again
                            s_tx_state <= TX_IDLE;
                        else
                            s_tx_p <= s_tx_p + 1;
                        end if;
                    end if;
                --
                when TX_CLIENT =>
                    if i_mac_tx_ready = '1' then
                        if i_tx_valid = '0' or (s_tx_cl_n = s_tx_cl_last) /= (i_tx_last = '1') then
                            -- Underrun or wrong last: the MAC aborts the frame
                            o_tx_underrun <= '1';
                            s_tx_state    <= TX_IDLE;
                        elsif i_tx_last = '1' then
                            s_tx_state <= TX_IDLE;
                        else
                            s_tx_cl_n <= s_tx_cl_n + 1;
                        end if;
                    end if;
            --
            end case;
            --
            -- register new replies (after the clearing above, so that nothing is lost)
            if s_arp_evt = '1' then
                s_arp_pend <= '1';
                s_arp_mac  <= s_evt_mac;
                s_arp_ip   <= s_evt_ip;
            end if;
            if s_icmp_evt = '1' then
                s_icmp_pend <= '1';
                s_icmp_mac  <= s_evt_mac;
                s_icmp_ip   <= s_evt_ip;
                s_icmp_len  <= s_evt_len;
                -- Type 8 -> 0: adjust checksum incrementally (RFC 1624), as
                -- not f_oc_add(not cs, x"F7FF"), but without end-around carry loop (f_oc_fold)
                v_s17       := ('0' & not unsigned(s_evt_cs)) + to_unsigned(16#F7FF#, 17);
                s_icmp_cs   <= std_logic_vector(not f_oc_fold(v_s17));
            end if;
        end if;
    end process proc_tx;

end architecture rtl;
