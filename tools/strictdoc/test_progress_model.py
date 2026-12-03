"""Self-test of progress_model: a Rust unit test is found by its #[test] attribute, not only by a
JUnit result, so a linked unit test whose result is missing from the report is still a linked
test (and the progress check reports it as a test without a passing result).

    python tools\\strictdoc\\test_progress_model.py      (tools\\check.ps1 runs it)
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import progress_model  # noqa: E402

SRC = """\
/// Some helper.
/// @relation(REQ-X)
pub fn helper() {}

/// A unit test.
/// @relation(REQ-X)
#[test]
fn a_unit_test() {
    assert!(true);
}

/// A unit test with more attributes.
#[test]
#[should_panic]
fn another_test() {
    panic!();
}

#[test]
fn before() {}
/// Not a test, right after one.
fn not_a_test() {}
""".splitlines()


class RustTestDetection(unittest.TestCase):
    def test_finds_test_functions_by_attribute(self):
        """@relation(REQ-PRJ-03, scope=function)"""
        f = progress_model.is_rust_test_function
        self.assertFalse(f(SRC, 1, 3), "a plain function counts as a test")
        self.assertTrue(f(SRC, 5, 10), "a #[test] function with its doc comment in the range")
        self.assertTrue(f(SRC, 7, 10), "a #[test] function with the range at the attribute")
        self.assertTrue(f(SRC, 12, 17), "a test with a second attribute")
        self.assertFalse(f(SRC, 21, 22), "the function after a test counts as a test")


if __name__ == "__main__":
    unittest.main(verbosity=1)
