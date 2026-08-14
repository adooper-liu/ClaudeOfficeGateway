# -*- coding: utf-8 -*-
import unittest

from stock_quote import StockQuoteError, _parse_one, normalize_symbol


class NormalizeSymbolTests(unittest.TestCase):
    def test_plain_shanghai_code(self):
        self.assertEqual(normalize_symbol("600519"), "sh600519")

    def test_plain_shenzhen_code(self):
        self.assertEqual(normalize_symbol("300750"), "sz300750")

    def test_a_share_prefix_case(self):
        self.assertEqual(normalize_symbol("SH600519"), "sh600519")

    def test_hk_prefix_lowercased(self):
        self.assertEqual(normalize_symbol("HK00700"), "hk00700")

    def test_us_ticker_prefix_lower_code_upper(self):
        self.assertEqual(normalize_symbol("usAAPL"), "usAAPL")
        self.assertEqual(normalize_symbol("usaapl"), "usAAPL")
        self.assertEqual(normalize_symbol("USAAPL"), "usAAPL")

    def test_unknown_rejected(self):
        with self.assertRaises(StockQuoteError):
            normalize_symbol("茅台")


class ParseOneTests(unittest.TestCase):
    def test_tencent_none_match_is_error(self):
        with self.assertRaises(StockQuoteError) as ctx:
            _parse_one('v_pv_none_match="1";')
        self.assertIn("未匹配", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
