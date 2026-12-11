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

-- eth_cmp_pkg.vhd
-- Common types, constants and helpers of the CMP block on the Ethernet MAC (eth_cmp), ported from
-- cmp_gfb_pkg. Difference to cmp_gfb_pkg: t_byte and t_byte_array come from eth_pkg (identical
-- declarations; a unit that uses both packages would otherwise see two homographs). Users of this
-- package therefore also use work.eth_pkg.
--
-- FIFO record (TX and RX), one DWORD per FIFO word:
--   DWORD 0      Timestamp[31:0] (ns)
--   DWORD 1      Timestamp[63:32]
--   DWORD 2      InterfaceId
--   DWORD 3      [31:16] VendorPayloadType, [15:11] flags, [10:0] PayloadLength in bytes
--   DWORD 4..N   payload, byte n+0 in [7:0] ... byte n+3 in [31:24]; unused lanes of the last DWORD = 0
-- Record flag bits map to CMP common flag bits: 11 -> 0, 12 -> 1, 13 -> 4, 14 -> 5, 15 -> 6 (SEG and bit 7
-- are handled by the block):
--   TX (Captured Data Message):  11 RECALC, 12 INSYNC, 13 DIR_ON_IF, 14 OVERFLOW, 15 ERROR_IN_PAYLOAD
--   RX (Transmit Data Message):  11 RELATIVE, others reserved (passed through)
-- All CMP header fields are big endian.

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use work.eth_pkg.all;
use work.eth_cmp_cfg_pkg.all;

package eth_cmp_pkg is

    constant c_cmp_ethertype     : std_logic_vector(15 downto 0) := x"99FE";
    constant c_cmp_version       : t_byte  := x"01";
    constant c_mt_data           : t_byte  := x"01";  -- Data Message (CM -> data sink)
    constant c_mt_control        : t_byte  := x"02";  -- Control Message (Data Sink Ready)
    constant c_mt_transmit       : t_byte  := x"04";  -- Transmit Data Message (data sink -> CM)
    constant c_pt_vendor         : t_byte  := x"FF";  -- Data Message Payload Type VENDOR_DATA_MSG
    constant c_eth_hdr_len       : natural := 14;     -- Ethernet header (added and removed by eth_mac)
    constant c_cmp_hdr_len       : natural := 8;
    constant c_cap_dm_hdr_len    : natural := 16;     -- Captured Data Message header
    constant c_tx_dm_hdr_len     : natural := 24;     -- Transmit Data Message header
    constant c_vendor_hdr_len    : natural := 4;      -- VendorId + VendorPayloadType
    constant c_eth_max_payload   : natural := 1500;   -- TX frame limit (Ethernet payload) at most
    constant c_tx_max_payload    : natural := c_eth_max_payload - c_cmp_hdr_len - c_cap_dm_hdr_len - c_vendor_hdr_len;  -- 1472
    constant c_eth_cycles_per_us : natural := 125;    -- GMII at 1 Gbit/s: i_eth_clk = 125 MHz

    -- Ethernet FCS (CRC-32, polynomial 0x04C11DB7 reflected, LSB first).
    -- Start value x"FFFFFFFF"; FCS = NOT crc, low byte sent first. Same as eth_pkg.f_crc32_byte
    -- (kept for the testbenches ported from cmp_gfb; own name, because a unit that uses both packages
    -- would otherwise see two homographs).
    function f_cmp_crc32_byte(crc : std_logic_vector(31 downto 0); d : t_byte) return std_logic_vector;

    -- FIFO size (TX and RX), set in eth_cmp_cfg_pkg. Fill levels count 0..depth inclusive,
    -- so they need log2(depth) + 1 bits.
    constant c_eth_cmp_fifo_dwords : positive := 2 ** c_eth_cmp_fifo_log2;
    subtype t_fifo_level is unsigned(c_eth_cmp_fifo_log2 downto 0);

    -- Record FIFO interfaces (ready/valid, one DWORD per transfer), split per direction.
    -- TX: writer -> FIFO
    type t_rec_tx_m2s is record
        data  : std_logic_vector(31 downto 0);
        valid : std_logic;
    end record t_rec_tx_m2s;
    -- TX: FIFO -> writer
    type t_rec_tx_s2m is record
        ready       : std_logic;
        free_dwords : t_fifo_level;      -- free space, conservative
    end record t_rec_tx_s2m;
    -- RX: FIFO -> reader
    type t_rec_rx_m2s is record
        data             : std_logic_vector(31 downto 0);
        valid            : std_logic;
        available_dwords : t_fifo_level; -- readable DWORDs of complete records, conservative
    end record t_rec_rx_m2s;
    -- RX: reader -> FIFO
    type t_rec_rx_s2m is record
        ready : std_logic;
    end record t_rec_rx_s2m;

    type t_rec_tx_m2s_array is array (natural range <>) of t_rec_tx_m2s;
    type t_rec_tx_s2m_array is array (natural range <>) of t_rec_tx_s2m;

    constant c_rec_tx_m2s_idle : t_rec_tx_m2s := (data => (others => '0'), valid => '0');
    constant c_rec_tx_s2m_idle : t_rec_tx_s2m := (ready => '0', free_dwords => (others => '0'));
    constant c_rec_rx_m2s_idle : t_rec_rx_m2s := (data => (others => '0'), valid => '0',
                                                  available_dwords => (others => '0'));
    constant c_rec_rx_s2m_idle : t_rec_rx_s2m := (ready => '0');

    -- Number of payload DWORDs of a record: (len + 3) / 4
    function f_rec_payload_dwords(len : unsigned(10 downto 0)) return natural;

    -- Number of DWORDs of a whole record (4 header DWORDs + payload), from header DWORD 3
    function f_rec_total_dwords(hdr3 : std_logic_vector(31 downto 0)) return natural;

    -- Record flags (DWORD 3 bits 15..11 as flags(4..0)) <-> CMP common flags byte
    function f_rec_flags_to_cmp(rec_flags : std_logic_vector(4 downto 0)) return t_byte;
    function f_cmp_to_rec_flags(cmp : t_byte) return std_logic_vector;

    -- Ceiling of log2(n)
    function f_log2c(n : positive) return natural;

    -- Byte lane 0..3 of a DWORD (lane 0 = bits 7..0)
    function f_lane_byte(w : std_logic_vector(31 downto 0); lane : natural range 0 to 3) return t_byte;

end package eth_cmp_pkg;

package body eth_cmp_pkg is

    function f_cmp_crc32_byte(crc : std_logic_vector(31 downto 0); d : t_byte) return std_logic_vector is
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
    end function f_cmp_crc32_byte;

    function f_rec_payload_dwords(len : unsigned(10 downto 0)) return natural is
    begin
        return (to_integer(len) + 3) / 4;
    end function f_rec_payload_dwords;

    function f_rec_total_dwords(hdr3 : std_logic_vector(31 downto 0)) return natural is
    begin
        return 4 + f_rec_payload_dwords(unsigned(hdr3(10 downto 0)));
    end function f_rec_total_dwords;

    function f_rec_flags_to_cmp(rec_flags : std_logic_vector(4 downto 0)) return t_byte is
    begin
        return '0' & rec_flags(4 downto 2) & "00" & rec_flags(1 downto 0);
    end function f_rec_flags_to_cmp;

    function f_cmp_to_rec_flags(cmp : t_byte) return std_logic_vector is
        variable v_r : std_logic_vector(4 downto 0);
    begin
        v_r := cmp(6 downto 4) & cmp(1 downto 0);
        return v_r;
    end function f_cmp_to_rec_flags;

    function f_log2c(n : positive) return natural is
        variable v_r : natural := 0;
    begin
        log2_loop : while 2 ** v_r < n loop
            v_r := v_r + 1;
        end loop log2_loop;
        return v_r;
    end function f_log2c;

    function f_lane_byte(w : std_logic_vector(31 downto 0); lane : natural range 0 to 3) return t_byte is
    begin
        case lane is
            when 0      => return w(7 downto 0);
            when 1      => return w(15 downto 8);
            when 2      => return w(23 downto 16);
            when others => return w(31 downto 24);
        end case;
    end function f_lane_byte;

end package body eth_cmp_pkg;
