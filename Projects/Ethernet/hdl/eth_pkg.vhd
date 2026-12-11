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

-- eth_pkg.vhd
-- Common types, constants and functions of the Ethernet layers (eth_mac, eth_ip, eth_udp).
-- Interfaces of the layers: see README.md, section 'Interfaces between the layers'.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

package eth_pkg is

    subtype t_byte is std_logic_vector(7 downto 0);
    type t_byte_array is array (natural range <>) of t_byte;

    -- Default MTU (IP packet per Ethernet frame). The layers derive all sizes from the
    -- generic g_mtu (jumbo frames: up to 9000).
    constant c_default_mtu     : natural := 1500;
    -- Maximum UDP payload per Ethernet frame at default MTU (MTU - 20 bytes IP - 8 bytes UDP)
    constant c_max_udp_payload : natural := 1472;

    -- EtherTypes
    constant c_ethertype_ipv4  : std_logic_vector(15 downto 0) := x"0800";
    constant c_ethertype_arp   : std_logic_vector(15 downto 0) := x"0806";
    constant c_ethertype_cmp   : std_logic_vector(15 downto 0) := x"99FE";   -- Capture Module Protocol (Raw)

    -- IP protocol numbers
    constant c_ip_proto_icmp   : std_logic_vector(7 downto 0)  := x"01";
    constant c_ip_proto_udp    : std_logic_vector(7 downto 0)  := x"11";

    -- Meta data of the Rx direction (stable from the first valid byte until "last").
    -- Each layer contains the meta data of the layer below it.
    type t_eth_meta is record
        dst_mac   : std_logic_vector(47 downto 0);
        src_mac   : std_logic_vector(47 downto 0);
        ethertype : std_logic_vector(15 downto 0);
    end record t_eth_meta;

    type t_ip_meta is record
        eth      : t_eth_meta;
        src_ip   : std_logic_vector(31 downto 0);
        dst_ip   : std_logic_vector(31 downto 0);
        protocol : std_logic_vector(7 downto 0);
    end record t_ip_meta;

    type t_udp_meta is record
        ip       : t_ip_meta;
        src_port : std_logic_vector(15 downto 0);
        dst_port : std_logic_vector(15 downto 0);
    end record t_udp_meta;

    -- Meta data of the send job (Tx direction). The source addresses come from generics or
    -- configuration ports of the respective layer.
    type t_eth_tx_meta is record
        dst_mac   : std_logic_vector(47 downto 0);
        ethertype : std_logic_vector(15 downto 0);
    end record t_eth_tx_meta;

    -- dst_mac/use_dst_mac: use_dst_mac = '1' -> dst_mac is the destination MAC of the Ethernet frame
    -- (peer cache of eth_ip is bypassed); '0' -> destination MAC from the peer cache, otherwise broadcast.
    type t_ip_tx_meta is record
        dst_ip      : std_logic_vector(31 downto 0);
        protocol    : std_logic_vector(7 downto 0);
        dst_mac     : std_logic_vector(47 downto 0);
        use_dst_mac : std_logic;
    end record t_ip_tx_meta;

    type t_udp_tx_meta is record
        dst_ip      : std_logic_vector(31 downto 0);   -- destination IP (goes to t_ip_tx_meta.dst_ip)
        dst_port    : std_logic_vector(15 downto 0);
        src_port    : std_logic_vector(15 downto 0);
        dst_mac     : std_logic_vector(47 downto 0);   -- goes to t_ip_tx_meta.dst_mac
        use_dst_mac : std_logic;                       -- goes to t_ip_tx_meta.use_dst_mac
    end record t_udp_tx_meta;

    -- Ethernet FCS (CRC-32, polynomial 0x04C11DB7, reflected, LSB first).
    -- Initial value x"FFFFFFFF"; FCS = NOT crc, least significant byte sent first.
    function f_crc32_byte(crc : std_logic_vector(31 downto 0); d : t_byte) return std_logic_vector;

    -- 16-bit one's complement addition (IP/ICMP checksum)
    function f_oc_add(a, b : unsigned(15 downto 0)) return unsigned;

    -- Smaller of two values (Quartus does not know minimum for natural even in VHDL-2008 mode)
    function f_min(a, b : natural) return natural;

    -- Ring buffer with size slots. Write and read pointers run from 0 to 2*size-1,
    -- so "empty" (equal pointers) can be distinguished from "full" (distance size).
    function f_rb_idx(ptr, size : natural) return natural;           -- memory address for a pointer
    function f_rb_add(ptr, n, size : natural) return natural;        -- advance pointer by n (<= size)
    function f_rb_fill(wp, rp, size : natural) return natural;       -- fill level

end package eth_pkg;

package body eth_pkg is

    function f_crc32_byte(crc : std_logic_vector(31 downto 0); d : t_byte) return std_logic_vector is
        variable v_c : std_logic_vector(31 downto 0);
    begin
        v_c             := crc;
        v_c(7 downto 0) := v_c(7 downto 0) xor d;
        bits : for i in 0 to 7 loop
            if v_c(0) = '1' then
                v_c := ('0' & v_c(31 downto 1)) xor x"EDB88320";
            else
                v_c := '0' & v_c(31 downto 1);
            end if;
        end loop bits;
        return v_c;
    end function f_crc32_byte;

    function f_oc_add(a, b : unsigned(15 downto 0)) return unsigned is
        variable v_s : unsigned(16 downto 0);
    begin
        v_s := ('0' & a) + ('0' & b);
        -- Feed carry back as a case distinction (not as addition of the carry bit):
        -- avoids in Quartus the adder with fed-back carry (combinational loop)
        if v_s(16) = '1' then
            return v_s(15 downto 0) + 1;
        end if;
        return v_s(15 downto 0);
    end function f_oc_add;

    function f_min(a, b : natural) return natural is
    begin
        if a < b then
            return a;
        end if;
        return b;
    end function f_min;

    function f_rb_idx(ptr, size : natural) return natural is
    begin
        if ptr >= size then
            return ptr - size;
        end if;
        return ptr;
    end function f_rb_idx;

    function f_rb_add(ptr, n, size : natural) return natural is
        variable v_sum : natural;
    begin
        v_sum := ptr + n;
        if v_sum >= 2 * size then
            return v_sum - 2 * size;
        end if;
        return v_sum;
    end function f_rb_add;

    function f_rb_fill(wp, rp, size : natural) return natural is
    begin
        if wp >= rp then
            return wp - rp;
        end if;
        return wp + 2 * size - rp;
    end function f_rb_fill;

end package body eth_pkg;
