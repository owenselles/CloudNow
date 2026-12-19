import unittest

from testflight_inputs import decode_what_to_test, is_valid_build_number


class TestFlightInputTests(unittest.TestCase):
    def test_accepts_integer_and_dotted_build_numbers(self):
        for value in ("1", "12", "9999", "12.0", "12.1", "12.1.2", "12.1.0", "9999.99.99"):
            with self.subTest(value=value):
                self.assertTrue(is_valid_build_number(value))

    def test_rejects_noncanonical_or_out_of_range_build_numbers(self):
        for value in ("", "0", "0.1", "01", "-12", "12.", "12..1", "12.01", "12.1.02",
                      "12.100", "12.1.100", "12.1.2.3", "10000", "12.a", " 12.1", "12.1\n"):
            with self.subTest(value=value):
                self.assertFalse(is_valid_build_number(value))

    def test_decodes_escaped_newlines_and_backslashes(self):
        notes = r"Verify login.\n\nCheck streaming.\nC:\\new\t"
        expected = "Verify login.\n\nCheck streaming.\nC:\\new\\t"
        self.assertEqual(decode_what_to_test(notes), expected)

    def test_keeps_actual_line_breaks_and_other_content(self):
        self.assertEqual(decode_what_to_test("First\nSecond\r\nThird\rFourth"), "First\nSecond\nThird\nFourth")
        self.assertEqual(decode_what_to_test(""), "")


if __name__ == "__main__":
    unittest.main()
