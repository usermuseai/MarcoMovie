# -*- coding: utf-8 -*-
# 黄果(视频精选) TVBox/Marco 爬虫源
# 接口: apl.hdstcj.com /api/session /api/state(全部467条) /api/play
import sys
sys.path.append('..')
from base.spider import Spider
import json
import urllib.request

API = "https://apl.hdstcj.com"
S = "mziyykqp"
UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"

class Spider(Spider):
    def init(self, extend=""):
        self.name = "黄果"
        self.token = ""
        self.videos = []

    def getName(self):
        return "黄果"

    def isVideoFormat(self, url):
        return ".m3u8" in url or ".mp4" in url

    def _req(self, path, data=None):
        headers = {"User-Agent": UA, "Origin": "https://static.xmygjykj.com",
                   "Referer": "https://static.xmygjykj.com/", "Accept": "*/*"}
        if self.token:
            headers["Authorization"] = "Bearer " + self.token
        body = None
        if data is not None:
            body = json.dumps(data).encode()
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(API + path, data=body, headers=headers,
                                     method="POST" if data is not None else "GET")
        with urllib.request.urlopen(req, timeout=15) as r:
            return json.loads(r.read().decode())

    def _session(self):
        # 每次新建会话, 避免沿用已耗尽的配额
        self.token = ""
        r = self._req("/api/session", {"uid": "", "s": S})
        self.token = r.get("token", "")

    def _load(self):
        if self.videos:
            return self.videos
        self._session()
        r = self._req("/api/state")
        self.videos = r.get("videos", [])
        return self.videos

    def _item(self, v):
        vid = str(v.get("id"))
        return {"vod_id": vid, "vod_name": v.get("title") or ("黄果 " + vid),
                "vod_pic": v.get("cover") or "", "vod_remarks": vid}

    def homeContent(self, filter):
        return {"class": [{"type_name": "全部", "type_id": "all"}]}

    def homeVideoContent(self):
        try:
            return {"list": [self._item(v) for v in self._load()[:30]]}
        except Exception:
            return {"list": []}

    def categoryContent(self, tid, pg, filter, extend):
        try:
            vs = self._load()
            pg = int(pg or 1)
            size = 30
            page = vs[(pg - 1) * size: pg * size]
            return {"list": [self._item(v) for v in page], "page": pg,
                    "pagecount": (len(vs) + size - 1) // size,
                    "limit": size, "total": len(vs)}
        except Exception:
            return {"list": []}

    def detailContent(self, array):
        vid = str(array[0])
        return {"list": [{"vod_id": vid, "vod_name": "黄果 " + vid, "vod_pic": "",
                          "vod_play_from": "黄果",
                          "vod_play_url": "播放$" + vid}]}

    def searchContent(self, key, quick, pg="1"):
        try:
            vs = [v for v in self._load() if key in str(v.get("id"))]
            return {"list": [self._item(v) for v in vs]}
        except Exception:
            return {"list": []}

    def playerContent(self, flag, id, vipFlags):
        try:
            self._session()
            r = self._req("/api/play", {"videoId": int(id)})
            return {"parse": 0, "playUrl": "", "url": r.get("url", "")}
        except Exception:
            return {"parse": 0, "playUrl": "", "url": ""}

def get_spider():
    return Spider()
