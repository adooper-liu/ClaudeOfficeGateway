# -*- coding: utf-8 -*-
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "injector"))
from app import (  # noqa: E402
    _looks_like_fx_query,
    _looks_like_stock_query,
)


def _user(*texts):
    return [{"role": "user", "content": t} for t in texts]


class StockTriggerTests(unittest.TestCase):
    def test_hits_on_price_word(self):
        self.assertTrue(_looks_like_stock_query(_user("茅台现在股价多少")))

    def test_stays_sticky_on_continue(self):
        msgs = _user("查一下宁德时代股票", "继续")
        self.assertTrue(_looks_like_stock_query(msgs))

    def test_amazon_product_does_not_trigger(self):
        self.assertFalse(_looks_like_stock_query(_user("从亚马逊抓取一个产品数据")))


class FxTriggerTests(unittest.TestCase):
    def test_hits_on_rate_word(self):
        self.assertTrue(_looks_like_fx_query(_user("美元兑人民币汇率")))

    def test_bare_dollar_on_amazon_does_not_trigger(self):
        self.assertFalse(_looks_like_fx_query(_user("这个亚马逊商品现在 49.99 美元")))


if __name__ == "__main__":
    unittest.main()
