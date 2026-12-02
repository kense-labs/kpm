// Shared assertion reporting and workspace for the test suite.

import std;

namespace kpm_test;

var fails: i64 = 0;
var test_dir: u8[>..] = [];

fn expect(ok: bool, msg: u8[:]) {
    if ok {
        write_stdout("pass ");
        write_stdout(msg);
        write_stdout("\n");
        flush_stdout();
        return;
    }
    fails += 1;
    write_stderr("FAIL ");
    write_stderr(msg);
    write_stderr("\n");
    flush_stderr();
}
