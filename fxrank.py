#!/usr/bin/env python3
"""
台灣各銀行外幣匯率排名（第一版）

用法（在「終端機」）：
    python3 fxrank.py                  # 預設：日圓、現鈔、銀行賣出（你拿台幣去買外幣）
    python3 fxrank.py USD              # 美金
    python3 fxrank.py JPY 50000        # 同時算出換 50,000 日圓要付多少台幣
    python3 fxrank.py JPY --spot       # 改看即期匯率（存進外幣帳戶）

只用 Python 內建模組。
排名只比牌告匯率，各銀行的手續費、網銀優惠、ATM 優惠都沒有算進去。
"""

import argparse
import http.cookiejar
import json
import os
import re
import ssl
import sys
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from html.parser import HTMLParser

UA = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 "
      "(KHTML, like Gecko) Version/17.0 Safari/605.1.15")

# 中文幣別名稱 → 代碼（頁面上沒寫代碼時用）
NAME2CODE = {
    "美金": "USD", "美元": "USD", "港幣": "HKD", "英鎊": "GBP", "澳幣": "AUD", "澳洲幣": "AUD",
    "澳元": "AUD", "加拿大幣": "CAD", "加幣": "CAD", "新加坡幣": "SGD", "新幣": "SGD",
    "瑞士法郎": "CHF", "日圓": "JPY", "日幣": "JPY", "日元": "JPY", "南非幣": "ZAR",
    "瑞典幣": "SEK", "紐西蘭幣": "NZD", "紐幣": "NZD", "紐元": "NZD", "泰銖": "THB", "泰幣": "THB",
    "歐元": "EUR", "人民幣": "CNY", "韓元": "KRW", "韓幣": "KRW",
}
CODE_RE = re.compile(r"\b(USD|HKD|GBP|AUD|CAD|SGD|CHF|JPY|ZAR|SEK|NZD|THB|EUR|CNY|KRW)\b")


class LayoutChanged(Exception):
    """銀行網頁改版，解析規則需要更新。"""


# ---------- 共用：把 HTML 表格拆成一列一列 ----------

class _Rows(HTMLParser):
    def __init__(self):
        super().__init__()
        self.rows, self._row, self._cell, self._skip = [], None, None, 0

    def handle_starttag(self, tag, attrs):
        if tag in ("script", "style"):
            self._skip += 1
        elif tag == "tr":
            self._row = []
        elif tag in ("td", "th") and self._row is not None:
            self._cell = []
        elif tag == "br" and self._cell is not None:
            self._cell.append(" ")

    def handle_endtag(self, tag):
        if tag in ("script", "style"):
            self._skip = max(0, self._skip - 1)
        elif tag in ("td", "th") and self._cell is not None and self._row is not None:
            self._row.append(re.sub(r"\s+", " ", "".join(self._cell)).strip())
            self._cell = None
        elif tag == "tr" and self._row is not None:
            self.rows.append(self._row)
            self._row = None

    def handle_data(self, data):
        if self._cell is not None and not self._skip:
            self._cell.append(data)


def table_rows(html):
    p = _Rows()
    p.feed(html)
    return p.rows


def currency_of(text):
    if "XAU" in text or "黃金" in text:      # 黃金報價不是外幣
        return None
    m = CODE_RE.search(text)
    if m:
        return m.group(1)
    compact = text.replace(" ", "")
    for name, code in NAME2CODE.items():
        if name in compact:
            return code
    return None


def num(s):
    s = (s or "").strip()
    try:
        v = float(s)
        return v if v > 0 else None
    except ValueError:
        return None


def by_columns(html, order, must_contain):
    """表格每列：幣別 + 4 個數字，order 指出這 4 欄分別是什麼。"""
    if not all(k in html for k in must_contain):
        raise LayoutChanged(f"找不到表頭 {must_contain}")
    out = {}
    for row in table_rows(html):
        if not row:
            continue
        label = " ".join(row[:2])
        code = currency_of(label)
        if not code:
            continue
        values = [c for c in row if re.fullmatch(r"[\d.]+|-|", c)]
        if len(values) < 2:
            continue
        rates = out.setdefault(code, {})
        for key, v in zip(order, values):
            if num(v):
                rates[key] = num(v)
    return out


# ---------- 各銀行的解析規則 ----------
# 欄位名稱：cash_buy 現鈔買入, cash_sell 現鈔賣出, spot_buy 即期買入, spot_sell 即期賣出

SPOT_CASH = ["spot_buy", "spot_sell", "cash_buy", "cash_sell"]
CASH_SPOT = ["cash_buy", "cash_sell", "spot_buy", "spot_sell"]


def parse_bok(html):
    return by_columns(html, SPOT_CASH, ["即期買入", "現金賣出"])


def parse_yuanta(html):
    return by_columns(html, SPOT_CASH, ["即期買入", "現鈔賣出"])


def parse_sunny(html):
    return by_columns(html, CASH_SPOT, ["現鈔買入匯率", "即期賣出匯率"])


def parse_tcbbank(html):
    return by_columns(html, CASH_SPOT, ["現鈔買入", "即期賣出"])


def parse_ktb(html):
    i = html.find("現鈔兌換新台幣匯率")
    if i < 0:
        raise LayoutChanged("找不到「現鈔兌換新台幣匯率」")
    start = html.rfind("<table", 0, i)
    end = html.find("</table>", i)
    return by_columns(html[start:end], SPOT_CASH, ["買入匯率", "賣出匯率"])


def parse_fubon(html):
    if "現鈔" not in html or "即期" not in html:
        raise LayoutChanged("找不到即期/現鈔表頭")
    out = {}
    for row in table_rows(html):
        code = currency_of(" ".join(row[:3]))
        if not code:
            continue
        nums = re.findall(r"\d+\.\d+", " ".join(row[2:]))
        if len(nums) >= 2:
            rates = out.setdefault(code, {})
            for key, v in zip(SPOT_CASH, nums):
                rates[key] = float(v)
    return out


def parse_firstbank(html):
    if "類別" not in html or "買入匯率" not in html:
        raise LayoutChanged("找不到表頭")
    out = {}
    for row in table_rows(html):
        if len(row) < 4:
            continue
        code, kind = currency_of(row[0]), row[1]
        if not code or kind not in ("即期", "現鈔"):
            continue
        prefix = "spot" if kind == "即期" else "cash"
        rates = out.setdefault(code, {})
        if num(row[2]):
            rates[f"{prefix}_buy"] = num(row[2])
        if num(row[3]):
            rates[f"{prefix}_sell"] = num(row[3])
    return out


def parse_esun(html):
    out = {}
    kind_map = {"即期匯率 銀行買入": "spot_buy", "即期匯率 銀行賣出": "spot_sell",
                "現金匯率 銀行買入": "cash_buy", "現金匯率 銀行賣出": "cash_sell"}
    for m in re.finditer(r'"name":"(\S+) ([^"]+)","description":"[^"]*","currency":"([A-Z]{3})",'
                         r'"currentExchangeRate":\{[^}]*?"price":"([\d.]+)"', html):
        _, kind, code, price = m.groups()
        if kind in kind_map:
            out.setdefault(code, {})[kind_map[kind]] = float(price)
    if not out:
        raise LayoutChanged("找不到 ExchangeRateSpecification 資料")
    return out


def parse_bot_csv(text):
    text = text.lstrip("\ufeff")
    if "Challenge" in text[:600] or "<html" in text[:200].lower():
        raise LayoutChanged("臺灣銀行擋下了程式（指令版抓不到；App 會改用內建瀏覽器，若 App 也抓不到請稍後再試）")
    out = {}
    for line in text.splitlines()[1:]:
        c = [x.strip() for x in line.split(",")]
        if len(c) < 4 or c[1] != "本行買入" or "本行賣出" not in c:
            continue
        j = c.index("本行賣出")
        # 格式：幣別,本行買入,現金,即期,(遠期…),本行賣出,現金,即期,(遠期…)
        rates = {"cash_buy": num(c[2]), "spot_buy": num(c[3]),
                 "cash_sell": num(c[j + 1]) if j + 1 < len(c) else None,
                 "spot_sell": num(c[j + 2]) if j + 2 < len(c) else None}
        out[c[0]] = {k: v for k, v in rates.items() if v}
    if not out:
        raise LayoutChanged("CSV 裡沒有匯率資料")
    return out


def parse_mega(text):
    try:
        data = json.loads(text)
    except ValueError:
        raise LayoutChanged("回傳的不是 JSON")
    out = {}
    for r in data.get("rates", []):
        code = r.get("currKey", "").split("|")[0]
        rates = {}
        for side in ("spot", "cash"):
            d = r.get(side) or {}
            if num(d.get("bid")):
                rates[f"{side}_buy"] = num(d.get("bid"))
            if num(d.get("ask")):
                rates[f"{side}_sell"] = num(d.get("ask"))
        if code and rates:
            out[code] = rates
    if not out:
        raise LayoutChanged("JSON 裡沒有 rates")
    return out


def _sinopac_json(text):
    m = re.search(r"\((\[.*\])\)\s*;?\s*$", text.strip(), re.S)
    if not m:
        raise LayoutChanged("不是預期的 JSONP 格式")
    data = json.loads(m.group(1))[0]
    if data.get("Header") not in (None, "SUCCESS"):
        raise LayoutChanged(f"介面回傳 {data.get('Header')}")
    return data.get("SubInfo", [])


def parse_sinopac(cash_text, remit_text):
    out = {}
    for prefix, text in (("cash", cash_text), ("spot", remit_text)):
        for row in _sinopac_json(text):
            code = currency_of(row.get("DataValue1", ""))
            if not code:
                continue
            rates = out.setdefault(code, {})
            if num(row.get("DataValue2")):
                rates[f"{prefix}_buy"] = num(row.get("DataValue2"))
            if num(row.get("DataValue3")):
                rates[f"{prefix}_sell"] = num(row.get("DataValue3"))
    return out


def parse_cathay(html):
    blocks = html.split('<div class="cubre-m-currency__name">')[1:]
    if not blocks:
        raise LayoutChanged("找不到 cubre-m-currency 區塊")
    out = {}
    for b in blocks:
        text = re.sub(r"<[^>]+>", " ", b[:8000])
        code = currency_of(text[:80])
        if not code:
            continue
        rates = {}
        for label, prefix in (("即期匯率", "spot"), ("現鈔匯率", "cash")):
            m = re.search(label + r"\s+([\d.]+)\s+([\d.]+)", text)
            if m:
                rates[f"{prefix}_buy"], rates[f"{prefix}_sell"] = float(m.group(1)), float(m.group(2))
        if rates:
            out[code] = rates
    return out



def parse_taishin(text):
    """台新：網頁用 document.writeln 輸出表格，先還原成 HTML。"""
    body = "".join(re.findall(r"document\.writeln\('(.*?)'\);", text, re.S))
    body = re.sub(r"\\u([0-9A-Fa-f]{4})", lambda m: chr(int(m.group(1), 16)), body)
    body = body.replace('\\"', '"').replace("\\/", "/")
    if "銀行買入" not in body or "現鈔買入" not in body:
        raise LayoutChanged("找不到即期/現鈔表格")
    out, mode = {}, None
    for row in table_rows(body):
        joined = "".join(row)
        if "幣別" in joined:
            mode = "cash" if "現鈔買入" in joined and "即期" not in joined else (
                "spot" if "銀行買入" in joined else None)
            continue
        code = currency_of(row[0]) if row else None
        if not mode or not code or len(row) < 3:
            continue
        buy = re.match(r"[\d.]+", row[1].strip())
        sell = re.match(r"[\d.]+", row[2].strip())
        rates = out.setdefault(code, {})
        if buy and num(buy.group()):
            rates[f"{mode}_buy"] = float(buy.group())
        if sell and num(sell.group()):
            rates[f"{mode}_sell"] = float(sell.group())
    return out


def parse_kgi(html):
    text = re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " | ", html))
    out = {}
    pat = re.compile(r"\|\s*([A-Z]{3})\s*\|[^|]*\|\s*即期買入\s*\|\s*([\d.\-]+)\s*\|\s*即期賣出\s*\|\s*([\d.\-]+)"
                     r"(?:\s*\|\s*現金買入\s*\|\s*([\d.\-]+)\s*\|\s*現金賣出\s*\|\s*([\d.\-]+))?")
    for m in pat.finditer(re.sub(r"(\|\s*)+", "| ", text)):
        code = m.group(1)
        if code in out:
            continue
        rates = {k: num(v) for k, v in zip(SPOT_CASH, m.groups()[1:]) if num(v)}
        if rates:
            out[code] = rates
    if not out:
        raise LayoutChanged("找不到「即期買入／現金買入」區塊")
    return out


def parse_hncb(text):
    try:
        data = json.loads(text)
    except ValueError:
        raise LayoutChanged("回傳的不是 JSON")
    out = {}
    for item in data:
        if item.get("TYPE"):          # 有 TYPE 的是遠期等其他匯率
            continue
        if "_time" not in out and item.get("DATE") and item.get("TIME"):
            try:
                out["_time"] = _dt.datetime.strptime(item["DATE"] + " " + item["TIME"][:5], "%Y-%m-%d %H:%M")
            except ValueError:
                pass
        name = item.get("DESC_CHI", "")
        prefix = "cash" if "現鈔" in name else "spot"
        code = currency_of(name.replace("現鈔", ""))
        if not code:
            continue
        rates = out.setdefault(code, {})
        if num(str(item.get("BUY_AMT_BOARD", ""))):
            rates[f"{prefix}_buy"] = num(str(item["BUY_AMT_BOARD"]))
        if num(str(item.get("SELL_AMT_BOARD", ""))):
            rates[f"{prefix}_sell"] = num(str(item["SELL_AMT_BOARD"]))
    if not out:
        raise LayoutChanged("JSON 裡沒有匯率")
    return out


def parse_yahoo(html):
    """Yahoo 股市銀行頁（備用來源）。欄位：即期買入、即期賣出、現金買入、現金賣出。"""
    plain = re.sub(r"<[^>]+>", "|", html)
    if not re.search(r"即期買入\|*即期賣出\|*現金買入\|*現金賣出", re.sub(r"\|+", "|", plain)):
        raise LayoutChanged("Yahoo 表頭改了")
    m = re.search(r"資料時間：\|*\s*(\d{1,2})/(\d{1,2})\s+(\d{1,2}:\d{2})", re.sub(r"\|+", "|", plain))
    if not m:
        raise LayoutChanged("找不到資料時間")
    month, day = int(m.group(1)), int(m.group(2))
    import datetime
    today = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None) + datetime.timedelta(hours=8)
    stamp = datetime.datetime(today.year, month, day)
    if stamp > today:
        stamp = stamp.replace(year=today.year - 1)
    max_age = 3 if today.weekday() in (5, 6, 0) else 1   # 週末/週一允許沿用上個營業日
    if (today.date() - stamp.date()).days > max_age:
        raise LayoutChanged(f"Yahoo 資料停在 {month}/{day}，太舊不採用")
    out = {}
    for chunk in html.split("table-row D(f)")[1:]:
        chunk = chunk.split(">", 1)[-1]          # 去掉被切開的開頭標籤殘段
        cells = [c.strip() for c in re.sub(r"<[^>]*>?", "|", chunk.split("</li>")[0]).split("|") if c.strip()]
        if len(cells) < 3 or not re.fullmatch(r"[A-Z]{3}", cells[1]):
            continue
        rates = {k: num(v) for k, v in zip(SPOT_CASH, cells[2:6]) if num(v)}
        if rates:
            out[cells[1]] = rates
    out["_note"] = "Yahoo"
    try:
        hh, mm = (int(x) for x in m.group(3).split(":"))
        out["_time"] = _dt.datetime(stamp.year, month, day, hh, mm)
    except ValueError:
        pass
    return out



def parse_chb(text):
    try:
        data = json.loads(text)
    except ValueError:
        raise LayoutChanged("回傳的不是 JSON")
    out = {}
    for item in data.get("datas", []):
        name = item.get("curname", "")
        m = re.search(r"\(([A-Z]{3})(-C)?\)", name)
        if not m:
            continue
        prefix = "cash" if (m.group(2) or "現鈔" in name) else "spot"
        rates = out.setdefault(m.group(1), {})
        if num(item.get("buy")):
            rates[f"{prefix}_buy"] = num(item.get("buy"))
        if num(item.get("sell")):
            rates[f"{prefix}_sell"] = num(item.get("sell"))
    if not out:
        raise LayoutChanged("JSON 裡沒有 datas")
    return out

# ---------- 牌告時間 ----------
# 只採用銀行「明確標示為牌告／掛牌／生效時間」的資料。
# 玉山、富邦、國泰、台新、台中的網頁時間其實是網頁產生的時間（等於查詢當下），不代表匯率更新時間，所以不採用。
import datetime as _dt

TIME_RULES = {
    # 銀行: (正規表示式, 年份是民國年嗎)
    # 群組順序固定為：年、月、日、時、分（時分可省略）
    "臺灣銀行": (r"TIME,(\d{4})/(\d{1,2})/(\d{1,2}) (\d{1,2}):(\d{2})", False),
    "元大銀行": (r"掛牌日期：\s*(\d{3})/(\d{1,2})/(\d{1,2})\s*更新時間：\s*(\d{1,2}):(\d{2})", True),
    "高雄銀行": (r"資料日期：\s*(\d{4})/(\d{1,2})/(\d{1,2})", False),
    "第一銀行": (r"資料生效日期\s*：\s*(\d{4})/(\d{1,2})/(\d{1,2}) (\d{1,2}):(\d{2})", False),
    "陽信銀行": (r"更新時間：\s*(\d{4})/(\d{1,2})/(\d{1,2}) (\d{1,2}):(\d{2})", False),
    "京城銀行": (r"牌告日期：\s*(\d{3})/(\d{1,2})/(\d{1,2})[\s\S]{0,300}?牌告時間：\s*(\d{1,2})[：:](\d{2})", True),
    "兆豐銀行": (r'"updateTime":"(\d{4})/(\d{1,2})/(\d{1,2}) (\d{1,2}):(\d{2})', False),
    "永豐銀行": (r"報價時間：\s*(\d{4})-(\d{1,2})-(\d{1,2}) (\d{1,2}):(\d{2})", False),
    "凱基銀行": (r"掛牌時間:\s*(\d{4})/(\d{1,2})/(\d{1,2}) (\d{1,2}):(\d{2})", False),
    "彰化銀行": (r'"update_time":"(\d{4})-(\d{1,2})-(\d{1,2}) (\d{1,2}):(\d{2})', False),
}


def extract_time(bank, texts):
    """回傳 (datetime, 是否只有日期)；找不到回傳 (None, False)。"""
    rule = TIME_RULES.get(bank)
    if not rule:
        return None, False
    pattern, roc = rule
    for text in texts:
        plain = re.sub(r"<[^>]+>", " ", text)
        m = re.search(pattern, plain)
        if not m:
            continue
        g = [int(x) for x in m.groups() if x is not None]
        year = g[0] + 1911 if roc else g[0]
        try:
            if len(g) >= 5:
                return _dt.datetime(year, g[1], g[2], g[3], g[4]), False
            return _dt.datetime(year, g[1], g[2]), True
        except ValueError:
            return None, False
    return None, False


def now_taipei():
    return _dt.datetime.now(_dt.timezone.utc).replace(tzinfo=None) + _dt.timedelta(hours=8)


def describe_time(t, date_only, now=None):
    """回傳 (狀態, 顯示文字)。狀態：fresh 最新 / stale 不是最新 / unknown 不明。"""
    now = now or now_taipei()
    if t is None:
        return "unknown", "時間不明"
    if date_only:
        if t.date() == now.date():
            return "unknown", "今日（時間不明）"
        return "stale", f"{t.month}/{t.day}（時間不明）"
    age = (now - t).total_seconds() / 60
    hm = t.strftime("%H:%M")
    if t.date() != now.date():
        return "stale", f"{t.month}/{t.day} {hm}"
    if age <= 60:
        return "fresh", f"最新 {hm}"
    return "stale", f"今日 {hm}"


AJAX = {"X-Requested-With": "XMLHttpRequest", "Accept": "application/json, text/javascript, */*"}

BANKS = [
    # (銀行名稱, 網址（可多個）, 解析函式, 額外的 HTTP 標頭, 測試用檔名)
    ("臺灣銀行", ["https://rate.bot.com.tw/xrt/flcsv/0/day"], parse_bot_csv, {}, ["pages/bot.csv"]),
    ("元大銀行", ["https://www.yuantabank.com.tw/bank/exchangeRate/hostccy.do"], parse_yuanta, {}, ["pages/yuanta.html"]),
    ("高雄銀行", ["https://ibank.bok.com.tw/PIB/ca/ca02102/CA02102_HOME.xhtml"], parse_bok, {}, ["pages/bok.html"]),
    ("玉山銀行", ["https://www.esunbank.com/zh-tw/personal/deposit/rate/forex/foreign-exchange-rates"], parse_esun, {}, ["pages/esun.html"]),
    ("第一銀行", ["https://ibank.firstbank.com.tw/NetBank/7/0201.html"], parse_firstbank, {}, ["pages/firstbank.html"]),
    ("陽信銀行", ["https://service.sunnybank.com.tw/portal/pt/pt02003/PT02003Index.xhtml"], parse_sunny, {}, ["pages/sunnybank.html"]),
    ("台中商銀", ["https://ibank.tcbbank.com.tw/PIB/cb5/cb501005/CB501005_01.faces"], parse_tcbbank, {}, ["pages/tcbbank.html"]),
    ("京城銀行", ["https://customer.ktb.com.tw/new/personal/interest_rate_inquire"], parse_ktb, {}, ["pages/ktb.html"]),
    ("台北富邦", ["https://www.fubon.com/Fubon_Portal/banking/Personal/deposit/exchange_rate/exchange_rate1.jsp"], parse_fubon, {}, ["pages/fubon.html"]),
    ("兆豐銀行", ["https://www.megabank.com.tw/api/client/ExchangeRate/GetRateData?sc_lang=zh-TW&sc_site=bank-zh-tw&dic_lang=zh-TW"],
     parse_mega, {**AJAX, "Referer": "https://www.megabank.com.tw/personal/savings/foreign-service/forex"}, ["api/mega_get.txt"]),
    ("永豐銀行", ["https://mma.sinopac.com/ws/share/rate/ws_exchange.ashx?exchangeType=CASH&Cross=genCASHResult",
              "https://mma.sinopac.com/ws/share/rate/ws_exchange.ashx?exchangeType=REMIT&Cross=genREMITResult"],
     parse_sinopac, {"Referer": "https://bank.sinopac.com/MMA8/bank/html/rate/bank_ExchangeRate.html"},
     ["api/sinopac_cash.txt", "api/sinopac_remit.txt"]),
    ("國泰世華", ["https://www.cathaybk.com.tw/cathaybk/personal/product/deposit/currency-billboard/"], parse_cathay, {}, ["api/cathay.txt"]),
    ("台新銀行", ["https://www.taishinbank.com.tw/eServiceA/transactionrate/transactionrateExport.jsp?no=5"], parse_taishin,
     {"Referer": "https://www.taishinbank.com.tw/TSB/personal/deposit/lookup/realtime/"},
     ["more/taishin/js_1__eServiceA_transactionrate_transactionrateExport.jsp"]),
    ("凱基銀行", ["https://www.kgibank.com.tw/zh-tw/personal/interest-rate/fx"], parse_kgi, {}, ["more/kgi/page.html"]),
    ("華南銀行", ["https://www.hncb.com.tw/hncb/rest/exRate/all"], parse_hncb,
     {**AJAX, "Referer": "https://www.hncb.com.tw/wps/portal/HNCB/web/HNCB/exchangeRate"}, ["more/hncb_api.json"]),
    ("合作金庫", ["https://tw.stock.yahoo.com/bank/0060000"], parse_yahoo, {}, ["more/yahoo/006.html"]),
    ("彰化銀行", ["https://www.bankchb.com/frontend/jsp/getG0100_query.jsp"], parse_chb,
     {**AJAX, "Origin": "https://www.bankchb.com", "Referer": "https://www.bankchb.com/frontend/G0100_query.jsp",
      "_warmup": "https://www.bankchb.com/frontend/G0100_query.jsp", "_post": True}, ["more/chb.json"]),
]


def fetch(url, extra_headers=None):
    """抓網頁。標頭裡的 _warmup 代表要先開某頁拿 cookie；_post 代表用 POST。"""
    extra = dict(extra_headers or {})
    warmup, post = extra.pop("_warmup", None), extra.pop("_post", False)
    opener = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()),
        urllib.request.HTTPSHandler(context=ssl.create_default_context()))
    base = {"User-Agent": UA, "Accept-Language": "zh-TW,zh;q=0.9"}
    if warmup:
        opener.open(urllib.request.Request(warmup, headers=base), timeout=25).read()
    req = urllib.request.Request(url, data=b"" if post else None, headers={**base, **extra})
    with opener.open(req, timeout=25) as r:
        raw = r.read(5_000_000)
        charset = r.headers.get_content_charset()
    for enc in filter(None, [charset, "utf-8", "big5", "cp950"]):
        try:
            return raw.decode(enc)
        except (LookupError, UnicodeDecodeError):
            pass
    return raw.decode("utf-8", errors="ignore")


def sanity(data):
    """丟掉明顯不合理的數字（買價高於賣價、現鈔比即期便宜），避免解析錯誤混進排名。"""
    meta = {k: data.pop(k) for k in list(data) if k.startswith("_")}
    clean = {}
    for code, r in data.items():
        ok = all(r.get(f"{s}_buy", 0) <= r.get(f"{s}_sell", 1e9) for s in ("spot", "cash"))
        if "cash_sell" in r and "spot_sell" in r and r["cash_sell"] < r["spot_sell"]:
            ok = False
        if ok and r:
            clean[code] = r
    clean.update(meta)
    return clean


OVERRIDES = {}   # 由 App 提供的資料，例如 {"臺灣銀行": "CSV 內容"}


def load(bank, offline_dir=None):
    name, urls, parser, headers, test_files = bank
    try:
        if name in OVERRIDES:
            texts = [OVERRIDES[name]]
        elif offline_dir:
            texts = []
            for fn in test_files:
                with open(os.path.join(offline_dir, fn), encoding="utf-8", errors="ignore") as f:
                    texts.append(f.read())
        else:
            texts = [fetch(u, headers) for u in urls]
        data = sanity(parser(*texts))
        if "_time" not in data:
            t, date_only = extract_time(name, texts)
            if t:
                data["_time"], data["_date_only"] = t, date_only
        return name, data, None
    except LayoutChanged as e:
        return name, {}, f"網頁可能改版：{e}"
    except Exception as e:
        return name, {}, f"抓取失敗：{type(e).__name__}"



# ---------- 可自行修改的設定（存在 fx_settings.json） ----------
# 第一次執行時會在本程式旁邊自動建立 fx_settings.json，之後直接改那個檔案即可，不用改程式。

SETTINGS_FILE = "fx_settings.json"

DEFAULT_SETTINGS = {
    "說明": [
        "fees：臨櫃用新台幣買外幣現鈔的手續費。type=flat 每筆固定 amount 元；type=pct 按台幣總額 percent%，最低 min 元。",
        "customer：該銀行客戶的手續費（加 --customer 時使用）；沒寫就跟非客戶一樣。",
        "sure：false 代表查不到可靠來源，排名會顯示「手續費待確認」，不會用 amount 的數字計算；打電話確認後把 sure 改成 true 並填入正確金額。",
        "confirmed_fx：已確認可以換外幣現鈔的分行，格式 {\"銀行\": {\"分行名稱\": \"可換幣別，例如 USD,JPY（不知道就留空字串）\"}}。",
        "列在 confirmed_fx 的分行會標 ✅，其他分行一律標 📞 需打電話確認。"
    ],
    "fees": {
        "臺灣銀行": {"type": "flat", "amount": 0, "sure": True, "note": "機場分行除外"},
        "兆豐銀行": {"type": "flat", "amount": 0, "sure": True},
        "第一銀行": {"type": "flat", "amount": 0, "sure": True},
        "彰化銀行": {"type": "flat", "amount": 0, "sure": True},
        "陽信銀行": {"type": "flat", "amount": 0, "sure": True, "note": "官網收費標準：外幣現鈔結購免收"},
        "國泰世華": {"type": "flat", "amount": 200, "sure": True, "note": "新台幣現金；從台幣帳戶扣款為 100"},
        "台新銀行": {"type": "flat", "amount": 300, "sure": True, "customer": {"type": "flat", "amount": 0}},
        "台北富邦": {"type": "flat", "amount": 100, "sure": True, "customer": {"type": "flat", "amount": 0}},
        "合作金庫": {"type": "flat", "amount": 100, "sure": True, "customer": {"type": "flat", "amount": 0},
                 "note": "官網收費標準"},
        "永豐銀行": {"type": "flat", "amount": 100, "sure": True},
        "玉山銀行": {"type": "flat", "amount": 100, "sure": True, "note": "官網常見問題：買賣外幣現鈔每筆 NTD100"},
        "高雄銀行": {"type": "flat", "amount": 100, "sure": True, "note": "官網外匯收費標準 114.02.11：買入、賣出外幣現鈔每筆 100"},
        "台中商銀": {"type": "flat", "amount": 100, "sure": False},
        "元大銀行": {"type": "flat", "amount": 100, "sure": True, "note": "官網外匯存匯業務收費標準 113.06.03：結購/結售每筆 NTD100"},
        "凱基銀行": {"type": "flat", "amount": 0, "sure": False,
                 "note": "官方收費表只列賣回外幣現鈔（非購自本行 1%），未列買入費用，請電話確認"},
        "京城銀行": {"type": "pct", "percent": 0.6, "min": 0, "sure": False},
        "華南銀行": {"type": "flat", "amount": 100, "sure": False},
    },
    "confirmed_fx": {},
}


# 舊版程式的預設值，用來判斷使用者有沒有改過
OLD_DEFAULT_FEES = {
    "玉山銀行": [{"type": "flat", "amount": 100, "sure": False}],
    "高雄銀行": [{"type": "flat", "amount": 100, "sure": False}],
    "元大銀行": [{"type": "flat", "amount": 100, "sure": False}],
    "凱基銀行": [{"type": "pct", "percent": 1.0, "min": 0, "sure": False}],
}


def settings_path():
    # App 版會用環境變數指定設定檔位置（~/Library/Application Support/外幣匯率比價/）
    env = os.environ.get("FXRANK_SETTINGS")
    if env:
        return env
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), SETTINGS_FILE)


def load_settings():
    path = settings_path()
    if not os.path.exists(path):
        try:
            os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
            with open(path, "w", encoding="utf-8") as f:
                json.dump(DEFAULT_SETTINGS, f, ensure_ascii=False, indent=2)
        except OSError:
            pass
        return DEFAULT_SETTINGS
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except ValueError as e:
        raise SystemExit(f"{SETTINGS_FILE} 格式有誤（{e}）。改壞了的話可以刪掉它，下次執行會重建預設值。")
    data.setdefault("fees", {})
    data.setdefault("confirmed_fx", {})
    # 新版程式加了新銀行或更新了預設值時：
    # 設定檔裡沒有的就補上；跟「舊版預設值」一模一樣（代表你沒改過）的就換成新的。你改過的不會動。
    added = False
    for bank, fee in DEFAULT_SETTINGS["fees"].items():
        mine = data["fees"].get(bank)
        if mine is None or any(mine == old for old in OLD_DEFAULT_FEES.get(bank, [])):
            if mine != fee:
                data["fees"][bank] = fee
                added = True
    if added:
        try:
            with open(path, "w", encoding="utf-8") as f:
                json.dump(data, f, ensure_ascii=False, indent=2)
        except OSError:
            pass
    return data


def fee_for(settings, bank, twd, customer=False):
    """回傳 (手續費或 None, 顯示文字, 是否確定)。"""
    info = settings["fees"].get(bank)
    if not info or not info.get("sure", False):
        return None, "待確認", False
    rule = info.get("customer", info) if customer else info
    if rule.get("type") == "pct":
        fee = max(twd * float(rule.get("percent", 0)) / 100, float(rule.get("min", 0)))
        text = f"{float(rule.get('percent', 0)):g}%"
    else:
        fee = float(rule.get("amount", 0))
        text = "免" if fee == 0 else f"{fee:g} 元"
    return fee, text, True


def fx_status(settings, b):
    """回傳 (狀態代碼, 說明文字)。狀態：confirmed / call / call_simple"""
    confirmed = settings["confirmed_fx"].get(b["b"], {})
    if b["n"] in confirmed:
        cur = confirmed[b["n"]]
        return "confirmed", "✅ 可換外幣現鈔" + (f"（{cur}）" if cur else "")
    if b.get("s"):
        return "call_simple", "📞 需打電話確認（簡易型分行，通常不辦外匯）"
    return "call", "📞 需打電話確認是否可換現鈔、有沒有你要的幣別"


# ---------- 分行資料（全台縣市／行政區） ----------
# 來源：金管會銀行局「金融機構基本資料」（2026/11/27 下載），只保留本程式有匯率的銀行。
# 這份名單只知道分行「在哪裡」，資料放在檔案最後面。

def load_branches():
    import base64
    import zlib
    return json.loads(zlib.decompress(base64.b64decode("".join(BRANCH_DATA.split()))).decode("utf-8"))


def match_area(branches, area):
    """area 可以是「台北市」「台北市大安區」「大安區」「新北市板橋」。回傳 (符合的分行, 錯誤訊息)。"""
    q = area.replace("臺", "台").replace(" ", "")
    cities = sorted({b["c"] for b in branches})
    city = next((c for c in cities if q.startswith(c)), None)
    rest = q[len(city):] if city else q
    pool = [b for b in branches if b["c"] == city] if city else branches
    if rest:
        key = rest.rstrip("區鄉鎮市") if len(rest) > 1 else rest
        hits = [b for b in pool if b["d"] and b["d"].startswith(key)]
        found = sorted({(b["c"], b["d"]) for b in hits})
        if not hits:
            near = sorted({b["d"] for b in pool if b["d"]})
            hint = f"{city}有分行的區：{'、'.join(near)}" if city else "請在前面加上縣市，例如 台北市大安區"
            return [], f"找不到「{area}」。{hint}"
        if len(found) > 1:
            return [], "「{}」不只一個地方：{}，請加上縣市。".format(area, "、".join(c + d for c, d in found))
        return hits, None
    if not city:
        return [], f"看不懂「{area}」，請用像「台北市」或「台北市大安區」的寫法。"
    return pool, None


# ---------- 全台各幣別最低匯率（給走勢圖、到價通知用） ----------

def market_best(results):
    """回傳 {幣別: {"cash": {...}, "spot": {...}}}：全台最低的賣出匯率、各銀行平均、每家銀行的價格。
    有今天的報價時，不採用前幾天的舊牌告（週末等全部都是舊的時候才用舊的）。"""
    best = {}
    today = now_taipei().date()
    for kind, key in (("cash", "cash_sell"), ("spot", "spot_sell")):
        cands = {}
        for name, data, err in results:
            if err:
                continue
            fresh, _ = describe_time(data.get("_time"), data.get("_date_only", False))
            t = data.get("_time")
            if t is not None and t.date() < today:
                fresh = "old"          # 前幾天的牌告，有今天的資料時不採用
            for code, r in data.items():
                if code.startswith("_") or not isinstance(r, dict) or not r.get(key):
                    continue
                cands.setdefault(code, []).append((r[key], name, fresh))
        for code, items in cands.items():
            usable = sorted([x for x in items if x[2] != "old"] or items)
            rate, bank, fresh = usable[0]
            best.setdefault(code, {})[kind] = {
                "rate": rate, "bank": bank, "freshness": fresh,
                "avg": round(sum(x[0] for x in usable) / len(usable), 6),   # 各銀行賣出價平均
                "worst": usable[-1][0],
                "count": len(usable),
                "banks": [{"bank": n, "rate": r, "freshness": f} for r, n, f in usable],
            }
    return best


def snapshot(offline=None):
    with ThreadPoolExecutor(max_workers=8) as pool:
        results = list(pool.map(lambda b: load(b, offline), BANKS))
    return {
        "generated_at": now_taipei().strftime("%Y-%m-%d %H:%M:%S"),
        "market": market_best(results),
        "errors": [{"bank": n, "message": e} for n, _, e in results if e],
    }


# ---------- 計算排名（給文字版和 App 共用） ----------

def build_result(args, settings):
    code = args.currency.upper()
    key = "spot_sell" if args.spot else "cash_sell"
    with_fee = bool(args.amount) and not args.spot   # 手續費只適用於臨櫃買現鈔

    area_branches, place = None, None
    if args.area:
        # 可以一次查好幾個地方，用逗號分開，例如「台北市大安區,台北市中正區」
        all_branches = load_branches()
        area_branches, seen, labels = [], set(), []
        for one in [x.strip() for x in args.area.replace("，", ",").split(",") if x.strip()]:
            found, err = match_area(all_branches, one)
            if err:
                return {"error": err}
            places = {(b["c"], b["d"]) for b in found}
            labels.append("".join(next(iter(places))) if len(places) == 1 else found[0]["c"])
            for b in found:
                uid = (b["b"], b["n"], b["a"])
                if uid not in seen:
                    seen.add(uid)
                    area_branches.append(b)
        place = "、".join(dict.fromkeys(labels))   # 去掉重複的地名

    with ThreadPoolExecutor(max_workers=8) as pool:
        results = list(pool.map(lambda b: load(b, args.offline), BANKS))
    market = market_best(results)

    no_branch = []
    if area_branches is not None:
        area_banks = {b["b"] for b in area_branches}
        no_branch = [n for n, _, _ in results if n not in area_banks]
        results = [r for r in results if r[0] in area_banks]

    rows, no_rate, errors = [], [], []
    for name, data, err in results:
        if err:
            errors.append({"bank": name, "message": err})
            continue
        rate = data.get(code, {}).get(key)
        if not rate:
            no_rate.append(name)
            continue
        row = {"bank": name, "rate": rate, "source": data.get("_note", "")}
        t = data.get("_time")
        row["rate_time"] = (t.strftime("%Y-%m-%d") if data.get("_date_only") else t.strftime("%Y-%m-%d %H:%M")) if t else None
        row["freshness"], row["time_text"] = describe_time(t, data.get("_date_only", False))
        if args.amount:
            row["twd"] = round(rate * args.amount, 2)
            fee, fee_text, sure = fee_for(settings, name, row["twd"], args.customer) if with_fee else (0, "", True)
            row.update(fee=fee, fee_text=fee_text, fee_sure=sure, total=round(row["twd"] + (fee or 0), 2))
        if area_branches is not None:
            mine = [b for b in area_branches if b["b"] == name]
            row["branch_count"] = len(mine)
            row["branches"] = []
            for b in mine:
                status, text = fx_status(settings, b)
                row["branches"].append({"name": b["n"], "address": b["a"], "tel": b["t"].rstrip("-"),
                                        "fx_status": status, "fx_text": text,
                                        "location_guessed": bool(b.get("g"))})
        rows.append(row)

    if with_fee:
        rows.sort(key=lambda r: r["total"])   # 手續費待確認的先只用匯率換算金額排序
    else:
        rows.sort(key=lambda r: r["rate"])
    for i, r in enumerate(rows, 1):
        r["rank"] = i

    known = [r["total"] for r in rows if with_fee and r["fee"] is not None]
    import datetime
    return {
        "currency": code,
        "rate_type": "spot" if args.spot else "cash",
        "rate_type_text": "即期賣出" if args.spot else "現鈔賣出",
        "amount": args.amount,
        "with_fee": with_fee,
        "customer": args.customer,
        "area": place,
        "generated_at": datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "ranking": rows[:args.top] if args.top else rows,
        "total_banks_ranked": len(rows),
        "spread": round(max(known) - min(known), 2) if len(known) >= 2 else None,
        "stale_count": sum(1 for r in rows if r["freshness"] == "stale"),
        "no_branch": no_branch,
        "no_rate": no_rate,
        "errors": errors,
        "market": market,
    }


# ---------- 文字版輸出 ----------

def print_text(res, args):
    if "error" in res:
        sys.exit(res["error"])
    rows, where = res["ranking"], (f"【{res['area']}】" if res["area"] else "")
    code, kind = res["currency"], res["rate_type_text"]

    if res["with_fee"]:
        print(f"\n{where}換 {res['amount']:,.0f} {code}（{kind}＋臨櫃手續費）總花費排名（低 → 高）\n")
        print(f"    {'銀行':<6}　{'匯率':<8}　{'匯率換算':>10}　{'手續費':>7}　{'總共要付':>10}")
        for r in rows:
            fee_col = r["fee_text"]
            total = f"NT$ {r['total']:,.0f}" + ("＋手續費" if r["fee"] is None else "")
            line = f"{r['rank']:>2}. {r['bank']:<6}　{r['rate']:<8g}　NT$ {r['twd']:>8,.0f}　{fee_col:>7}　{total:>12}"
            line += f"　〔{r['time_text']}{'・' + r['source'] if r['source'] else ''}〕"
            print(line)
        if res["spread"] is not None:
            print(f"\n最便宜和最貴差 NT$ {res['spread']:,.0f}")
    else:
        print(f"\n{where}{code}　{kind}匯率排名（低 → 高，越低越划算）\n")
        for r in rows:
            line = f"{r['rank']:>2}. {r['bank']:<6}　{r['rate']:<8g}"
            if res["amount"]:
                line += f"　換 {res['amount']:,.0f} {code} ≈ NT$ {r['twd']:,.0f}"
            line += f"　〔{r['time_text']}{'・' + r['source'] if r['source'] else ''}〕"
            print(line)
    if args.top and res["total_banks_ranked"] > len(rows):
        print(f"（只顯示前 {len(rows)} 名，共 {res['total_banks_ranked']} 家）")
    if not rows:
        print("（沒有任何銀行提供這個幣別的牌告）")

    if res["area"] and rows:
        limit = None if args.all_branches else 3
        print(f"\n── {res['area']} 的分行（依上面排名）──")
        for r in rows:
            print(f"\n{r['rank']:>2}. {r['bank']}（{r['branch_count']} 間）")
            for b in r["branches"][:limit]:
                guessed = "（位置由分行名稱推測）" if b["location_guessed"] else ""
                print(f"    • {b['name']}　{b['address']}　☎ {b['tel']}{guessed}")
                print(f"      {b['fx_text']}")
            if limit and r["branch_count"] > limit:
                print(f"    …還有 {r['branch_count'] - limit} 間，加 --all-branches 看全部")
        if res["no_branch"]:
            print(f"\n此區沒有分行：{'、'.join(res['no_branch'])}")

    if res["no_rate"]:
        print(f"\n沒有{kind}牌告：{'、'.join(res['no_rate'])}")
    for e in res["errors"]:
        print(f"⚠️ {e['bank']}：{e['message']}")
    if res["with_fee"]:
        who = "銀行客戶價" if res["customer"] else "非客戶價（加 --customer 看客戶價）"
        print(f"\n※ 手續費為臨櫃用新台幣買現鈔，採{who}。「待確認」的銀行金額尚未含手續費，臨櫃前請先問清楚。")
        print(f"※ 手續費可在 {SETTINGS_FILE} 修改。")
    elif res["rate_type"] == "cash":
        print("\n※ 加上金額（例如 JPY 50000）會把臨櫃手續費一起算進去。")
    if res["area"]:
        print("※ 分行名單只確定地點；能不能換現鈔、有沒有你要的幣別，標 📞 的請先打電話確認。")
    if res.get("stale_count"):
        print(f"※ 〔今日 hh:mm〕或日期較早的是銀行最後一次掛牌（多為下午收盤價），不是最新報價；"
              f"跟〔最新〕的銀行比較時要注意。共 {res['stale_count']} 家。")
    print("※ 匯率僅供參考，實際以銀行臨櫃為準。")


def main():
    ap = argparse.ArgumentParser(description="台灣各銀行外幣匯率排名")
    ap.add_argument("currency", nargs="?", default="JPY", help="幣別代碼，例如 JPY、USD、EUR")
    ap.add_argument("amount", nargs="?", type=float, help="要換多少外幣（可省略）")
    ap.add_argument("--spot", action="store_true", help="看即期匯率（預設看現鈔）")
    ap.add_argument("--customer", action="store_true", help="我是該銀行客戶（部分銀行免手續費）")
    ap.add_argument("--area", help="只看某縣市／行政區有分行的銀行，例如 台北市大安區、新北市、高雄市")
    ap.add_argument("--all-branches", action="store_true", help="列出每家銀行在該區的所有分行（預設最多 3 間）")
    ap.add_argument("--top", type=int, help="只顯示前幾名，例如 --top 5")
    ap.add_argument("--json", action="store_true", help="輸出 JSON（給 Mac App 使用）")
    ap.add_argument("--list-areas", action="store_true", help="列出有分行的縣市和行政區（JSON）")
    ap.add_argument("--bot-csv", metavar="FILE", help=argparse.SUPPRESS)   # App 用瀏覽器抓到的臺銀 CSV
    ap.add_argument("--offline", metavar="DIR", help=argparse.SUPPRESS)
    ap.add_argument("--snapshot", action="store_true", help="只輸出全台各幣別最低匯率（JSON，給到價通知用）")
    args = ap.parse_args()

    if args.list_areas:
        order = ["台北市", "新北市", "基隆市", "桃園市", "新竹市", "新竹縣", "苗栗縣", "台中市", "彰化縣", "南投縣",
                 "雲林縣", "嘉義市", "嘉義縣", "台南市", "高雄市", "屏東縣", "宜蘭縣", "花蓮縣", "台東縣",
                 "澎湖縣", "金門縣", "連江縣"]
        areas = {}
        for b in load_branches():
            areas.setdefault(b["c"], set())
            if b["d"]:
                areas[b["c"]].add(b["d"])
        out = [{"city": c, "districts": sorted(areas[c])} for c in order if c in areas]
        print(json.dumps(out, ensure_ascii=False))
        return

    if args.bot_csv:
        try:
            with open(args.bot_csv, encoding="utf-8-sig") as f:
                OVERRIDES["臺灣銀行"] = f.read()
        except OSError:
            pass

    if args.snapshot:
        print(json.dumps(snapshot(args.offline), ensure_ascii=False))
        return

    settings = load_settings()
    res = build_result(args, settings)
    if args.json:
        print(json.dumps(res, ensure_ascii=False, indent=2))
        if "error" in res:
            sys.exit(1)
    else:
        print_text(res, args)


# ---------- 分行資料（壓縮後內嵌，請勿手動修改） ----------
BRANCH_DATA = """
eNq0vcmSHEfSJvgqlDpViTBK3Nx8Me/j/xpz6tlOI3OY7jmNTAtAEgQBZGIhQCZYAAiAWLlgB4mtALzLNCIycZpXmE/NzM1tdTf3
9Km/OxkZHuHQNDdTU1P99Pv+h//rb//j3/7T345Ovz08eefz2RNHt/f+9uXf/ne8dXj65u7eo89fP8Tv/xm/by883e4dbF9/9en1
o92jO9v9E59P7+9O/bXdPzh69eTT6xO7x3+ysjj66Sa+8F/xhaLclLzqeFU3eOd/sm+B3/9n/G7uhN//y9/+0//6n/+3//K//N9f
Ji36fPfh9sz+9rtv1VsJo+SHYFHVwRT230+cLHcPL9smCVZ2VbeOSXgLf39g0r426ejeR9xq+/a6MkkPUl3DMnr98PL2wlmMML7/
6e2eZWazKVlTsEZYVu67VqpbZ1uJb/hW0luvv1L3OTr92+GVZ4OJVaFMPDr9YnvqkTJ0ex1fOafs7g2tNiX+VxUFGyxV99WWzjHz
8+9XP1/7xjFTv/X6Kwzg59OXcCv9gK5dg7FlUxkzP70+kzaz3ZQ1qxnvrTS31Vaau+cZur359vO/vnXHU71lTcTDD7+SZa+esEYZ
iamonvLw0KXN1tysyqpljPdj2d9z2dykSfLdd7sfn+5uXHJt3T/Ynf3h8PUd9UJPVfPRU2eOLjwhu5lnt3noHVYRL9nw0Psb9sPZ
3zdzOK+ewWC5Jqq3+ulJU+oZTU9eNMPEvHYt/cRrmpgVRrM3sb/hgnmJcTn8/Y1jn37r9Ve7nw92dx7TXOzypiLf1GXTsKY3zNxJ
G5Y5ZO/htn50h0y+RU9VXYNt313cnr1JT5IXeaNWbdoSK6Uzo9bfs3+w/a0zrXx2YXfjmWulfIusVNfk3FPPtuLhOokZKTYtLwWr
jJH9LXsj+ztnOsezz44uP3aMVG/hjvoa3M+pP7bXv6cJGD5ltZbjz1rwsoTj0Zaa+/aTsL995nC++2v75kV8/9vefbC9uEebzf7B
p7d/YHrTiFqrBebSeO6fdD1OXZelqFO7oblrtsfBo0xu0HStX8t409oQC29UbQMrBBG8Sm/X6q6zdpizt7av7m2xdV8gb5recM4/
VvZqP543PduNoEdeje015x9nPvHH14+uehu3fIsWkLoGF/nd2e3N8yoMq+34i286XtesNAul/2pvSX+H7CjCX83qLVoo6praSdTu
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
pHkPUqWNpg65/ZmklDQ5tae+hqN32661Dk+/Su6S0ZhUx/xVG+pfVn3txve0rezFWGd9moz7VHzvKrfU3T8b9s9GJ1n9FCtyGWMD
Ovfw4UmaR5Ir/eGDhJwj3KQt9V4nlRHnbgQ53KQK3TA0GnlhR9dUDeBbmwVkpLH6Qag4MoxRrxGiPmQyKq1w8Qi1ACiPR8RhRSkf
6AIJkpill34+vHdvRhCpFZwD0dIGgXaxYgbh7oOJKWaf01Vk66cOsEFVrdistSwDgbgwOnOmvZLjwcPFM1WbgRMJCVILWic4iyhP
hcdJozzFKl91SjBigV4vLTy9VcoXxtn6Qu/YH+uBOfGYe+RM9RrVkOMd3AAXQIP/Wt4hT/ZHbknEg+YlImRTW7GWLVrhYZZ+Sa2Y
GJirqVKNGDWmIxGPuPLs+rDfdy6dCCRVCAK+kj3zaPVZ4euCdFWFsutmAdFu4pg4SfmuXlgH2tZIYjvU74zafTcLuN8T2ei5TPpl
7Ut/gB0f/9ssoFSPP7hpBQvZRvzUOoEJX8ECbSrNEs2ImEWz1Ej8KjAAXYjVi80CzZGYLTnk29a0Zj7TNsP/S8+eES7rxL6RM7OH
sSndZSY60OqUQ+X3mLMZ2dcsH2TEpnRm1A8swYuKis9qnnE/zzPqd2zarTLwkOQiV7IrS/dBvZDYVt9DosEKCLj1Vn1Skyt0120h
IqIYlGEXa7lsOJbpR2aATSR2KZovhe+GiN2zadba0hAm/Ph0KgbBFnvynITESQku/8jE8dDatQKREemt4aFJUi8F4OYpQbBObERa
uGzubvv+UUAaEaRXnELEqUcSDBbNs4BHLn3onZdniYiVhkdM9cKSJogPGbCW8OXNOidKOM7phJR6YcEKAQuTAsdfBGMGvyC6dcbs
8Nf9w18P5kUotS85i/9BnJSv5KuUNk+ugA+rhbfnQf+i6tg6Wx5lE0Fu9uD7iRHa/fSEVhGIfyvfJQADguTdSmNDFaIcNcNBFo1x
WYP3chOiavHEmgWiaLHpPVtfsWHJ+hHCFTCjJUOWmabNFRmVHOVNQv4UKlskCb9ZoDaa8FY/Ps1VbWNlF8i2FWMHlXkxeER7Oqx4
G+3pXna3o1qgbB1kST8Kt9+mcQvzquBZiX1Tp9EZMHmcYhudsGayBSPM9rMy7exnlm0WCPAyX/W8EVifdTKyGZPajZp0E9/wG9sz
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
xwpt4b6JtYWr8eWt2bZJ/S5XgowlT0z+TXcWam4OwiF/+OC2z+dSGCTdBuaS9CpXkYQqRkxXNZsM18zV5MISxSqjal+AngMsqOs2
pDWlx7qCb2s4mkoHRIK2xcN1rhJrSLZSa3IK028++7cBvyP3bPis/FNHlWgeBxsq0dILXS1raBYcHQFEIO3a7RVpGKeAbDsBTrkY
axDCr9ZeUCdgg3GJESNj0aU4uiu7erc5OY86cuVf0Odkk7LuwPMJoV/r4FcP0mdDPv+zOhCM7Wlp2cAvkRb5HJ1dM4oYGdba0r8v
tFt6/XWN0K48ASVdEyh2MX4JDJhwQYYJJkhH7soV/uSryEihBSqhSyS7srvsGumTVkn+joE9ByA6Wm/YvklTT06BM3Irde4mBijO
bDkmr8dcAGyG29E4b03pM7EoLwvKXb5nBDCqQNGZhByVBkhdbajtS8P3j9uxusU0DsfmLKhZB0BWCrdbQg3tE27PMSPJQ/Tnj+g1
PrtD6DmKWKZKlxXchtT4gGJio7tJbp8Xi/rRA3p2FTrtY/JMTZ9Ps9fzQRiVao/RLnv7DYTUT/GaUYftABAaEMe11nxSI3JoDUj2
WMfXwKqMiA26VZ3eQGyQZu5cvw/OJraDN4k5sAvo+Ets5wmn1BkfyBmwmdST7j4luJVcujLnXPXT59XY/FwV4rrqupjZ47r7ZTbt
jyfSnjBMyeKi1y9OjQmmakgw1ZHRIUzxYPK6Id0qtWxVva8PH1FJbnN6Q/1O6vJZTh+gI948b5ANln8USmBo9Cek3roN+ixymLCs
kuaRyoxBdzWNGmK5NBQj+n4Dm0x8bhmEGQvg9kLvMPIG8K3ytncnjLxNRVyurdtznlxHWIbtSAUU7s6J4rr7emZLMgkJVkZZFYsB
H81mav4NE5MBdQn3gtcwGaQXvE7uvO89nQL3i/M1N011AePh77cDRfRuZks4o4guPfpMBWuTGakDKRtWsG6rYPrNVrCWx8iyP4or
H9u9adVzUSQq0zWYYKA5uMEVRWrXnLjpYJZmQrAwZdmyn4f3fCIl08yl/dbPQkRv9i3joOjNv448GswsrJL2hQ/tJxds+tXfB2EC
dkHQxn3QilLbsxGNV/d9XGErUFrf4sUuNGoOFhEBIkx+akxURdMDtontGM9ve0S5kkhm3bbPp/EDeRJGgtRA320QRpIezyqh6jZU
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
nzN0Cg==
"""




if __name__ == "__main__":
    if sys.version_info < (3, 8):
        sys.exit("需要 Python 3.8 以上。")
    main()
