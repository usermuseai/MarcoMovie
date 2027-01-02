# -*- coding: utf-8 -*-
# 黄色仓库 TVBox/Marco 爬虫源 (自适应域名 v2)
# 快路径: 先直连上次已知域名(和 v2 写死域名一样快); 失败才跟随入口域名
# 444.9949hsck.cc 的 301 拿到新域名再重试, 避免每次都解析导致超时。
import sys
sys.path.append('..')
from base.spider import Spider
import json
import urllib.request
import urllib.parse

UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"
KNOWN_BASE = "https://111.addck.cc"
ENTRIES = ["https://444.9949hsck.cc", "https://333.adcck.cc"]
CLASSES = [("最新", ""), ("日韩AV", "日韩AV"), ("国产系列", "国产系列"), ("欧美", "欧美"),
           ("成人动漫", "成人动漫"), ("日本有码", "日本有码"), ("无码中文字幕", "无码中文字幕"),
           ("有码中文字幕", "有码中文字幕"), ("日本无码", "日本无码"), ("国产视频", "国产视频"),
           ("欧美高清", "欧美高清"), ("动漫剧情", "动漫剧情"), ("骑兵破解", "骑兵破解")]

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None

class Spider(Spider):
    def init(self, extend=""):
        self.name = "黄色仓库"
        self.base = KNOWN_BASE
        self.type_map = {}

    def getName(self):
        return "黄色仓库"

    def isVideoFormat(self, url):
        return ".m3u8" in url or ".mp4" in url

    def _headers(self):
        return {"User-Agent": UA, "Accept": "*/*", "Accept-Encoding": "identity"}

    def _fetch_text(self, url):
        try:
            rsp = self.fetch(url, headers=self._headers())
            return rsp.text
        except Exception:
            pass
        req = urllib.request.Request(url, headers=self._headers())
        with urllib.request.urlopen(req, timeout=8) as r:
            return r.read().decode()

    def _resolve_base(self):
        # 只在已知域名失效时调用: 跟随入口 301 拿到当前域名
        opener = urllib.request.build_opener(_NoRedirect)
        for entry in ENTRIES:
            try:
                req = urllib.request.Request(entry + "/", headers=self._headers())
                opener.open(req, timeout=6)
                return entry
            except urllib.error.HTTPError as e:
                loc = e.headers.get("Location") or ""
                if loc:
                    p = urllib.parse.urlparse(loc)
                    if p.netloc:
                        return "https://" + p.netloc
            except Exception:
                continue
        return KNOWN_BASE

    def _api_once(self, base, params):
        url = base + "/api.php/provide/vod/?" + urllib.parse.urlencode(params)
        data = json.loads(self._fetch_text(url))
        if data.get("code") != 1:
            raise ValueError("bad code")
        return data

    def _api(self, params):
        try:
            return self._api_once(self.base, params)
        except Exception:
            pass
        # 已知域名失效(可能已换域名): 解析入口拿到新域名重试一次
        new_base = self._resolve_base()
        if new_base != self.base:
            self.base = new_base
            self.type_map = {}
            return self._api_once(self.base, params)
        raise

    def _types(self):
        if self.type_map:
            return self.type_map
        try:
            d = self._api({"ac": "list", "pg": 1})
            for c in d.get("class", []):
                self.type_map[c.get("type_name")] = c.get("type_id")
        except Exception:
            pass
        return self.type_map

    def _item(self, v):
        return {"vod_id": str(v.get("vod_id")), "vod_name": v.get("vod_name") or "",
                "vod_pic": v.get("vod_pic") or "", "vod_remarks": v.get("vod_remarks") or v.get("type_name") or ""}

    def homeContent(self, filter):
        return {"class": [{"type_name": n, "type_id": t or "all"} for n, t in CLASSES]}

    def homeVideoContent(self):
        try:
            d = self._api({"ac": "detail", "pg": 1})
            return {"list": [self._item(v) for v in d.get("list", [])]}
        except Exception:
            return {"list": []}

    def categoryContent(self, tid, pg, filter, extend):
        pg = int(pg or 1)
        try:
            params = {"ac": "detail", "pg": pg}
            if tid and tid != "all":
                t = self._types().get(tid)
                if t:
                    params["t"] = t
            d = self._api(params)
            return {"list": [self._item(v) for v in d.get("list", [])], "page": pg,
                    "pagecount": d.get("pagecount", pg), "limit": d.get("limit", 20),
                    "total": d.get("total", 0)}
        except Exception:
            return {"list": []}

    def detailContent(self, array):
        vid = str(array[0])
        try:
            d = self._api({"ac": "detail", "ids": vid})
            v = (d.get("list") or [{}])[0]
            return {"list": [{"vod_id": vid, "vod_name": v.get("vod_name") or "",
                              "vod_pic": v.get("vod_pic") or "",
                              "vod_content": v.get("vod_content") or "",
                              "vod_play_from": v.get("vod_play_from") or "播放",
                              "vod_play_url": v.get("vod_play_url") or ""}]}
        except Exception:
            return {"list": []}

    def searchContent(self, key, quick, pg="1"):
        try:
            d = self._api({"ac": "detail", "wd": key, "pg": int(pg or 1)})
            return {"list": [self._item(v) for v in d.get("list", [])],
                    "page": int(pg or 1), "pagecount": d.get("pagecount", 1),
                    "total": d.get("total", 0)}
        except Exception:
            return {"list": []}

    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "playUrl": "", "url": id,
                "header": {"User-Agent": UA, "Referer": (self.base or KNOWN_BASE) + "/"}}

def get_spider():
    return Spider()
