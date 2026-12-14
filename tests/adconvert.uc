// The tests' way to the blocklist conversion (xray_mosdns.adconvert):
//   ucode -L <repo>/root/usr/share/ucode tests/adconvert.uc <in> <block-out> <allow-out> <wild-out> <keys-out>
// Prints the counts as JSON.
'use strict';

import { convert_file } from 'xray_mosdns.adconvert';

print(sprintf('%J\n', convert_file(ARGV[0], ARGV[1], ARGV[2], ARGV[3], ARGV[4])));
