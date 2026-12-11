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

-- eth_udp.vhd
-- UDP layer between eth_ip and a client (application, later CMP).
-- One byte per clock in the Ethernet clock (125 MHz). Interfaces: README.md, section 'Interfaces between the layers'.
-- Behavior like the UDP part of the former udp_ki_rx/udp_ki_tx, no buffers (the application buffers).
--
--   * Receive (from eth_ip, i_rx_*, no ready): only packets with
--     i_rx_meta.protocol = 17 (UDP) are evaluated, all others are ignored. The IP payload area begins
--     with the 8-byte UDP header (source port, destination port, length, checksum).
--     - A packet is accepted if destination port = g_my_port and 8 <= UDP length <= g_mtu - 20.
--       Otherwise it is discarded (nothing at the client, pulse o_rx_pkt_drop after the end of the packet).
--     - Only the UDP payload is output (o_rx_*): without header, truncated to the UDP length
--       (IP bytes behind it are ignored). The stream runs one byte behind the
--       input; the last payload byte is output with o_rx_last only after the last from eth_ip (2 clocks later),
--       because only then are checksum and error status known.
--       There can be gaps between the bytes (as at the input).
--     - o_rx_error = '1' (only with o_rx_last): eth_ip reports an error (FCS, truncated
--       IP packet), the IP packet is shorter than the UDP length, or the UDP checksum is
--       wrong. The sink accepts a packet only if no error is present at last.
--     - UDP checksum: 0 in the header = not used, is accepted. Otherwise ones' complement sum
--       over pseudo header (source IP, destination IP from i_rx_meta, protocol 17, UDP length),
--       UDP header and payload (odd length padded with 0); valid at x"FFFF".
--     - o_rx_meta (t_udp_meta: meta from eth_ip, source/destination port) is set at the eighth byte of an
--       accepted packet and stays until the eighth byte of the next accepted
--       packet, so it is stable from the first o_rx_valid to o_rx_last and with o_rx_pkt.
--     - o_rx_pkt: 1-clock pulse per accepted packet that ended without error (together with
--       o_rx_last). A packet without payload (UDP length 8) delivers no byte, only o_rx_pkt
--       (as before: it sets the UDP destination but stores nothing in the receive buffer).
--       With o_rx_pkt the application can remember the UDP destination (o_rx_meta) (decision B).
--     - o_rx_pkt_drop: 1-clock pulse per discarded UDP packet (wrong port, invalid length,
--       wrong checksum), for diagnostics only. Packets that eth_ip reports as faulty
--       (FCS) are not counted.
--   * Transmit: send job i_tx_req_valid/o_tx_req_ready with i_tx_req_meta (destination IP, destination/source port,
--     destination MAC and switch use_dst_mac, both passed on unchanged to eth_ip) and
--     i_tx_req_len (UDP payload bytes, 1 .. g_mtu - 28). Other lengths are rejected with a pulse on
--     o_tx_req_reject (nothing is sent; length 0 does not send anything today either).
--     o_tx_req_ready = '1' as long as the layer is free (does not depend on i_tx_req_valid).
--     Then the layer places the send job at eth_ip (destination IP, protocol 17, length = len + 8),
--     sends the UDP header (source port and destination port from the send job, length = len + 8,
--     checksum 0 as today) and then passes the client bytes through
--     (o_ip_tx_* = i_tx_*, o_tx_ready = i_ip_tx_ready, purely combinatorial).
--     - Contract for the client (taken over from eth_ip/eth_mac): From the first o_tx_ready it must
--       supply a byte (i_tx_valid = '1') in every clock with o_tx_ready = '1', i_tx_last exactly
--       on the i_tx_req_len-th byte. i_tx_valid must not depend on o_tx_ready. If a
--       byte is missing or i_tx_last does not match, the MAC aborts the frame; eth_ip and this layer
--       report o_tx_underrun and are free again, the client must discard the rest.
--     - Towards eth_ip the layer keeps to the same contract: The 8 header bytes are ready
--       without a gap and without dependency on i_ip_tx_ready.
--     - A UDP checksum when transmitting is not possible in streaming (it is in the header before
--       the data), therefore 0 (= not used).
--   * g_mtu: maximum IP total length (default 1500, jumbo up to 9000), maximum UDP payload length
--     g_mtu - 28. g_mtu of eth_ip (and eth_mac) must be at least as large: eth_ip rejects
--     too long send jobs only with its own o_tx_req_reject, which does not arrive here.
-- One clock (i_clk), asynchronous reset i_rst (already synchronized to i_clk). No CDC.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;

entity eth_udp is
    generic (
        g_my_port : std_logic_vector(15 downto 0) := x"1234";        -- own UDP port (4660)
        g_mtu     : positive                      := c_default_mtu   -- maximum IP total length (68 .. 9000)
    );
    port (
        i_clk             : in  std_logic;
        i_rst             : in  std_logic;
        -- Rx from eth_ip (sink, no ready): IP payload area
        i_rx_data         : in  t_byte;
        i_rx_valid        : in  std_logic;
        i_rx_last         : in  std_logic;
        i_rx_error        : in  std_logic;
        i_rx_meta         : in  t_ip_meta;
        -- Rx to client (source, no ready): UDP payload
        o_rx_data         : out t_byte     := (others => '0');
        o_rx_valid        : out std_logic  := '0';
        o_rx_last         : out std_logic  := '0';
        o_rx_error        : out std_logic  := '0';
        o_rx_meta         : out t_udp_meta := (ip       => (eth      => (dst_mac   => (others => '0'),
                                                                         src_mac   => (others => '0'),
                                                                         ethertype => (others => '0')),
                                                            src_ip   => (others => '0'),
                                                            dst_ip   => (others => '0'),
                                                            protocol => (others => '0')),
                                               src_port => (others => '0'),
                                               dst_port => (others => '0'));
        o_rx_pkt          : out std_logic  := '0';   -- pulse: packet delivered without error
        o_rx_pkt_drop     : out std_logic  := '0';   -- pulse: UDP packet discarded (diagnostics)
        -- Tx from client: send job
        i_tx_req_valid    : in  std_logic;
        o_tx_req_ready    : out std_logic;
        i_tx_req_meta     : in  t_udp_tx_meta;
        i_tx_req_len      : in  std_logic_vector(15 downto 0);   -- UDP payload bytes
        -- Tx from client: data
        i_tx_data         : in  t_byte;
        i_tx_valid        : in  std_logic;
        i_tx_last         : in  std_logic;
        o_tx_ready        : out std_logic;
        -- Tx to eth_ip: send job
        o_ip_tx_req_valid : out std_logic                     := '0';
        i_ip_tx_req_ready : in  std_logic;
        o_ip_tx_req_meta  : out t_ip_tx_meta                  := (dst_ip      => (others => '0'),
                                                                  protocol    => (others => '0'),
                                                                  dst_mac     => (others => '0'),
                                                                  use_dst_mac => '0');
        o_ip_tx_req_len   : out std_logic_vector(15 downto 0) := (others => '0');   -- len + 8
        -- Tx to eth_ip: data (UDP header, then client bytes)
        o_ip_tx_data      : out t_byte;
        o_ip_tx_valid     : out std_logic;
        o_ip_tx_last      : out std_logic;
        i_ip_tx_ready     : in  std_logic;
        -- Events (1-clock pulses)
        o_tx_req_reject   : out std_logic                     := '0';
        o_tx_underrun     : out std_logic                     := '0'
    );
end entity eth_udp;

architecture rtl of eth_udp is

    constant c_udp_hdr   : natural := 8;                    -- UDP header
    constant c_rx_max    : natural := g_mtu - 20;           -- largest IP payload area
    constant c_tx_max    : natural := g_mtu - 28;           -- largest UDP payload length when transmitting

    -- Ones' complement folding of a 17-bit sum (add the carry back again). Formulated as a selection:
    -- "s(15 downto 0) + s(16)" directly after an addition is merged by Quartus into an
    -- adder with end-around carry and reported as a combinatorial loop.
    function f_oc_fold(s : unsigned(16 downto 0)) return unsigned is
    begin
        if s(16) = '1' then
            return s(15 downto 0) + 1;
        end if;
        return s(15 downto 0);
    end function f_oc_fold;

    ---------------------------------------------------------------------------
    -- Receive
    ---------------------------------------------------------------------------
    signal s_rx_n       : natural range 0 to c_rx_max + 1   := 0;   -- index of the next input byte
    signal s_rx_udp     : std_logic                         := '0'; -- packet is UDP
    signal s_rx_sport   : std_logic_vector(15 downto 0)     := (others => '0');
    signal s_rx_dport   : std_logic_vector(15 downto 0)     := (others => '0');
    signal s_rx_ulen    : natural range 0 to 65535          := 0;   -- UDP length according to header
    signal s_rx_hi      : t_byte                            := (others => '0');  -- byte 4 or 6 of the header
    signal s_rx_cs0     : std_logic                         := '0'; -- checksum in header = 0
    signal s_rx_fwd     : std_logic                         := '0'; -- packet accepted (from the ninth byte)
    signal s_rx_ph      : unsigned(18 downto 0)             := (others => '0');  -- pseudo header without length
    signal s_rx_acc     : unsigned(31 downto 0)             := (others => '0');  -- sum header + payload
    signal s_rx_hold    : t_byte                            := (others => '0');  -- held-back payload byte
    signal s_rx_hold_v  : std_logic                         := '0';
    -- Completion after the last from eth_ip (two stages); the values of the packet are held at last
    -- so that a directly following packet does not overwrite them
    signal s_fin1       : std_logic                         := '0';
    signal s_fin2       : std_logic                         := '0';
    signal s_fin_fwd    : std_logic                         := '0'; -- packet accepted
    signal s_fin_ierr   : std_logic                         := '0'; -- eth_ip reports error
    signal s_fin_short  : std_logic                         := '0'; -- IP packet shorter than the UDP length
    signal s_fin_tot    : unsigned(31 downto 0)             := (others => '0');  -- total sum

    ---------------------------------------------------------------------------
    -- Transmit
    ---------------------------------------------------------------------------
    type t_tx_state is (TX_IDLE, TX_REQ, TX_HDR, TX_DATA);
    signal s_tx_state   : t_tx_state                        := TX_IDLE;
    signal s_tx_hdr     : t_byte_array(0 to 7)              := (others => (others => '0'));  -- shifts out
    signal s_tx_k       : natural range 0 to 7              := 0;   -- index of the header byte
    signal s_tx_n       : natural range 0 to c_tx_max       := 0;   -- index of the client byte
    signal s_tx_n_last  : natural range 0 to c_tx_max       := 0;   -- index of the last client byte

begin

    chk_mtu : assert g_mtu >= 68 and g_mtu <= 9000
        report "eth_udp: g_mtu muss zwischen 68 und 9000 liegen" severity failure;

    ---------------------------------------------------------------------------
    -- Receive
    ---------------------------------------------------------------------------
    proc_rx : process(all)
        variable v_n   : natural range 0 to c_rx_max + 1;
        variable v_fwd : std_logic;
        variable v_acc : unsigned(31 downto 0);
        variable v_s17 : unsigned(16 downto 0);
        variable v_sum : unsigned(15 downto 0);
        variable v_bad : std_logic;
    begin
        if i_rst = '1' then
            s_rx_n        <= 0;
            s_rx_udp      <= '0';
            s_rx_fwd      <= '0';
            s_rx_hold_v   <= '0';
            s_fin1        <= '0';
            s_fin2        <= '0';
            s_fin_fwd     <= '0';
            o_rx_valid    <= '0';
            o_rx_last     <= '0';
            o_rx_error    <= '0';
            o_rx_pkt      <= '0';
            o_rx_pkt_drop <= '0';
        elsif rising_edge(i_clk) then
            o_rx_valid    <= '0';
            o_rx_last     <= '0';
            o_rx_error    <= '0';
            o_rx_pkt      <= '0';
            o_rx_pkt_drop <= '0';
            s_fin1        <= '0';
            s_fin2        <= s_fin1;
            --
            if i_rx_valid = '1' then
                v_n   := s_rx_n;
                v_fwd := s_rx_fwd;
                v_acc := s_rx_acc;
                --
                -- first byte: add up pseudo header (source IP, destination IP, protocol)
                if v_n = 0 then
                    v_fwd     := '0';
                    v_acc     := (others => '0');
                    s_rx_ph   <= resize(unsigned(i_rx_meta.src_ip(31 downto 16)), 19)
                                 + resize(unsigned(i_rx_meta.src_ip(15 downto 0)), 19)
                                 + resize(unsigned(i_rx_meta.dst_ip(31 downto 16)), 19)
                                 + resize(unsigned(i_rx_meta.dst_ip(15 downto 0)), 19)
                                 + resize(unsigned(c_ip_proto_udp), 19);
                    if i_rx_meta.protocol = c_ip_proto_udp then
                        s_rx_udp <= '1';
                    else
                        s_rx_udp <= '0';
                    end if;
                end if;
                --
                -- UDP header
                case v_n is
                    when 0 | 2 | 4 | 6 =>
                        s_rx_hi <= i_rx_data;
                    when 1 =>
                        s_rx_sport <= s_rx_hi & i_rx_data;
                    when 3 =>
                        s_rx_dport <= s_rx_hi & i_rx_data;
                    when 5 =>
                        s_rx_ulen <= to_integer(unsigned(std_logic_vector'(s_rx_hi & i_rx_data)));
                    when 7 =>
                        -- header complete: check port and length. According to eth_ip, i_rx_meta is stable from the
                        -- first valid to last and is taken over directly here.
                        if s_rx_hi = x"00" and i_rx_data = x"00" then
                            s_rx_cs0 <= '1';
                        else
                            s_rx_cs0 <= '0';
                        end if;
                        if s_rx_udp = '1' and s_rx_dport = g_my_port
                           and s_rx_ulen >= c_udp_hdr and s_rx_ulen <= c_rx_max then
                            v_fwd              := '1';
                            o_rx_meta.ip       <= i_rx_meta;
                            o_rx_meta.src_port <= s_rx_sport;
                            o_rx_meta.dst_port <= s_rx_dport;
                        end if;
                    when others =>
                        null;
                end case;
                s_rx_fwd <= v_fwd;
                --
                -- checksum over header and payload (only up to the UDP length; length known from byte 6)
                if v_n < 6 or v_n < s_rx_ulen then
                    if v_n mod 2 = 0 then
                        v_acc := v_acc + unsigned(std_logic_vector'(i_rx_data & x"00"));
                    else
                        v_acc := v_acc + unsigned(i_rx_data);
                    end if;
                end if;
                s_rx_acc <= v_acc;
                --
                -- payload: hold one byte back, output the previous one
                if s_rx_fwd = '1' and v_n >= c_udp_hdr and v_n < s_rx_ulen then
                    if s_rx_hold_v = '1' then
                        o_rx_data  <= s_rx_hold;
                        o_rx_valid <= '1';
                    end if;
                    s_rx_hold   <= i_rx_data;
                    s_rx_hold_v <= '1';
                end if;
                --
                -- end of packet from eth_ip: completion only for UDP with complete header
                if i_rx_last = '1' then
                    s_rx_n <= 0;
                    if s_rx_udp = '1' and v_n >= c_udp_hdr - 1 then
                        s_fin1 <= '1';
                    end if;
                    s_fin_fwd  <= v_fwd;
                    s_fin_ierr <= i_rx_error;
                    if v_n + 1 < s_rx_ulen then
                        s_fin_short <= '1';
                    else
                        s_fin_short <= '0';
                    end if;
                elsif v_n <= c_rx_max then
                    s_rx_n <= v_n + 1;
                end if;
            end if;
            --
            -- completion, stage 1: total sum with pseudo header (incl. UDP length)
            if s_fin1 = '1' then
                s_fin_tot <= s_rx_acc + resize(s_rx_ph, 32) + to_unsigned(s_rx_ulen, 32);
            end if;
            --
            -- completion, stage 2: fold, check, output last byte
            if s_fin2 = '1' then
                v_s17 := resize(s_fin_tot(15 downto 0), 17) + resize(s_fin_tot(31 downto 16), 17);
                v_sum := f_oc_fold(v_s17);
                if s_rx_cs0 = '0' and v_sum /= x"FFFF" then
                    v_bad := '1';
                else
                    v_bad := '0';
                end if;
                if s_fin_fwd = '1' then
                    if s_rx_hold_v = '1' then
                        o_rx_data   <= s_rx_hold;
                        o_rx_valid  <= '1';
                        o_rx_last   <= '1';
                        o_rx_error  <= s_fin_ierr or s_fin_short or v_bad;
                        s_rx_hold_v <= '0';
                    end if;
                    if s_fin_ierr = '0' and s_fin_short = '0' and v_bad = '0' then
                        o_rx_pkt <= '1';
                    end if;
                end if;
                -- discarded: port/length (not accepted), too short or wrong checksum;
                -- if eth_ip itself reports an error (FCS), the packet is not counted as discarded
                if s_fin_ierr = '0' and (s_fin_fwd = '0' or s_fin_short = '1' or v_bad = '1') then
                    o_rx_pkt_drop <= '1';
                end if;
            end if;
        end if;
    end process proc_rx;

    ---------------------------------------------------------------------------
    -- Transmit
    ---------------------------------------------------------------------------
    asg_tx_req_ready : o_tx_req_ready <= '1' when s_tx_state = TX_IDLE else '0';

    asg_tx_ready : o_tx_ready <= i_ip_tx_ready when s_tx_state = TX_DATA else '0';

    -- Data to eth_ip: header from the shift register, then client
    proc_ip_tx_out : process(all)
    begin
        case s_tx_state is
            when TX_HDR =>
                o_ip_tx_data  <= s_tx_hdr(0);
                o_ip_tx_valid <= '1';
                o_ip_tx_last  <= '0';
            when TX_DATA =>
                o_ip_tx_data  <= i_tx_data;
                o_ip_tx_valid <= i_tx_valid;
                o_ip_tx_last  <= i_tx_last;
            when others =>
                o_ip_tx_data  <= (others => '0');
                o_ip_tx_valid <= '0';
                o_ip_tx_last  <= '0';
        end case;
    end process proc_ip_tx_out;

    proc_tx : process(all)
        variable v_len : natural range 0 to 65535;
        variable v_l   : unsigned(15 downto 0);
    begin
        if i_rst = '1' then
            s_tx_state        <= TX_IDLE;
            o_ip_tx_req_valid <= '0';
            o_tx_req_reject   <= '0';
            o_tx_underrun     <= '0';
        elsif rising_edge(i_clk) then
            o_tx_req_reject <= '0';
            o_tx_underrun   <= '0';
            --
            case s_tx_state is
                --
                when TX_IDLE =>
                    if i_tx_req_valid = '1' then
                        v_len := to_integer(unsigned(i_tx_req_len));
                        if v_len = 0 or v_len > c_tx_max then
                            o_tx_req_reject <= '1';
                        else
                            -- UDP header as in the former udp_ki_tx: source port, destination port, length = len + 8, checksum 0
                            v_l         := to_unsigned(v_len + c_udp_hdr, 16);
                            s_tx_hdr(0) <= i_tx_req_meta.src_port(15 downto 8);
                            s_tx_hdr(1) <= i_tx_req_meta.src_port(7 downto 0);
                            s_tx_hdr(2) <= i_tx_req_meta.dst_port(15 downto 8);
                            s_tx_hdr(3) <= i_tx_req_meta.dst_port(7 downto 0);
                            s_tx_hdr(4) <= std_logic_vector(v_l(15 downto 8));
                            s_tx_hdr(5) <= std_logic_vector(v_l(7 downto 0));
                            s_tx_hdr(6) <= x"00";
                            s_tx_hdr(7) <= x"00";
                            s_tx_n_last       <= v_len - 1;
                            o_ip_tx_req_meta  <= (dst_ip      => i_tx_req_meta.dst_ip,
                                                  protocol    => c_ip_proto_udp,
                                                  dst_mac     => i_tx_req_meta.dst_mac,
                                                  use_dst_mac => i_tx_req_meta.use_dst_mac);
                            o_ip_tx_req_len   <= std_logic_vector(v_l);
                            o_ip_tx_req_valid <= '1';
                            s_tx_state        <= TX_REQ;
                        end if;
                    end if;
                --
                when TX_REQ =>
                    -- send job to eth_ip; accepted when it is ready
                    if i_ip_tx_req_ready = '1' then
                        o_ip_tx_req_valid <= '0';
                        s_tx_k            <= 0;
                        s_tx_state        <= TX_HDR;
                    end if;
                --
                when TX_HDR =>
                    if i_ip_tx_ready = '1' then
                        s_tx_hdr <= s_tx_hdr(1 to 7) & x"00";
                        if s_tx_k = 7 then
                            s_tx_n     <= 0;
                            s_tx_state <= TX_DATA;
                        else
                            s_tx_k <= s_tx_k + 1;
                        end if;
                    end if;
                --
                when TX_DATA =>
                    if i_ip_tx_ready = '1' then
                        if i_tx_valid = '0' or (s_tx_n = s_tx_n_last) /= (i_tx_last = '1') then
                            -- underrun or wrong last: the MAC aborts the frame
                            o_tx_underrun <= '1';
                            s_tx_state    <= TX_IDLE;
                        elsif i_tx_last = '1' then
                            s_tx_state <= TX_IDLE;
                        else
                            s_tx_n <= s_tx_n + 1;
                        end if;
                    end if;
            --
            end case;
        end if;
    end process proc_tx;

end architecture rtl;
