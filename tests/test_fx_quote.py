# -*- coding: utf-8 -*-
import unittest

from fx_quote import (
    FxQuoteError,
    _parse_sina_body,
    normalize_currency,
    parse_pair,
)


class NormalizeCurrencyTests(unittest.TestCase):
    def test_iso_passthrough(self):
        self.assertEqual(normalize_currency("usd"), "USD")
        self.assertEqual(normalize_currency("CNY"), "CNY")

    def test_chinese_alias(self):
        self.assertEqual(normalize_currency("美元"), "USD")
        self.assertEqual(normalize_currency("人民币"), "CNY")
        self.assertEqual(normalize_currency("港币"), "HKD")

    def test_empty_rejected(self):
        with self.assertRaises(FxQuoteError):
            normalize_currency("   ")

    def test_unknown_rejected(self):
        with self.assertRaises(FxQuoteError):
            normalize_currency("比特币")

    def test_identity_pair_is_one(self):
        from fx_quote import get_fx_rate

        q = get_fx_rate("USD", "USD", 50)
        self.assertEqual(q.rate, 1.0)
        self.assertEqual(q.converted, 50.0)
        self.assertEqual(q.source, "identity")


class ParsePairTests(unittest.TestCase):
    def test_two_codes(self):
        self.assertEqual(parse_pair("USD", "CNY"), ("USD", "CNY"))

    def test_slash_in_base(self):
        self.assertEqual(parse_pair("USD/CNY", ""), ("USD", "CNY"))

    def test_chinese_pair(self):
        self.assertEqual(parse_pair("美元", "人民币"), ("USD", "CNY"))


class ParseSinaBodyTests(unittest.TestCase):
    def test_parses_rate_time_date_and_name(self):
        body = (
            'var hq_str_fx_susdcny="'
            "14:13:51,6.7427,6.7445,6.7501,128,6.7423,6.7441,6.7313,6.7436,"
            '美元人民币,-0.0963,-0.0065,0.0128,说明,0,0,,2026-08-14";'
        )
        parsed = _parse_sina_body(body)
        self.assertEqual(parsed["rate"], 6.7427)
        self.assertEqual(parsed["time"], "14:13:51")
        self.assertEqual(parsed["date"], "2026-08-14")
        self.assertEqual(parsed["name"], "美元人民币")
        self.assertEqual(parsed["bid"], 6.7423)
        self.assertEqual(parsed["ask"], 6.7441)

    def test_empty_payload_rejected(self):
        with self.assertRaises(FxQuoteError):
            _parse_sina_body('var hq_str_fx_sxxxx="";')


if __name__ == "__main__":
    unittest.main()
