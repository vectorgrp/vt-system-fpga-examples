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

-- eth_cmp_cfg_pkg.vhd
-- Project configuration of the CMP block on the Ethernet MAC (eth_cmp), ported from cmp_gfb_cfg_pkg.
-- This is the only file a project edits to change the size of the record FIFOs.
--   FIFO depth (TX and RX) = 2**c_eth_cmp_fifo_log2 DWORDs; c_eth_cmp_fifo_log2 >= 9 (512 DWORDs).
-- The depth is given as log2 on purpose: it keeps the depth a power of two, and a constant in another
-- package can derive widths from it without calling a function during elaboration.
-- With jumbo frames (g_mtu of eth_cmp > 1500) the records of one received frame must fit into the RX FIFO
-- as a whole (free space is taken at the first record of a frame): use at least 12 (4096 DWORDs) then.

package eth_cmp_cfg_pkg is

    constant c_eth_cmp_fifo_log2 : natural := 11;   -- 2048 DWORDs

end package eth_cmp_cfg_pkg;
