# -*- coding: utf-8 -*-
# 黄果短剧 TVBox/Marco 爬虫源
# 接口: /api/home/latest /api/videos/category/{route} /api/videos/tag/{tag}
#       /api/search?q= /api/videos/{id} /api/videos/{id}/episodes/{ep}/playback
import sys
sys.path.append('..')
from base.spider import Spider
import json
import urllib.request
import urllib.parse

BASE = "https://de5514.pqhybuxo.cc"
UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0_2 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"
CLASSES = [("最新", "latest"), ("AI短剧", "ai-duanju"), ("AI漫剧", "ai-manju"),
           ("都市", "tag:都市"), ("古风", "tag:古风"), ("穿越", "tag:穿越"),
           ("现代", "tag:现代"), ("校园", "tag:校园"), ("后宫", "tag:后宫")]

class Spider(Spider):
    def init(self, extend=""):
        self.name = "黄果短剧"

    def getName(self):
        return "黄果短剧"

    def isVideoFormat(self, url):
        return ".m3u8" in url or ".mp4" in url

    def _req(self, path, data=None):
        headers = {"User-Agent": UA, "Referer": BASE + "/", "Accept": "*/*",
                   "Accept-Encoding": "identity"}
        if data is not None:
            headers["Content-Type"] = "application/json"
        # 优先用宿主 fetch(requests), 失败再 urllib
        try:
            if data is not None:
                rsp = self.fetch(BASE + path, headers=headers, data=json.dumps(data).encode())
            else:
                rsp = self.fetch(BASE + path, headers=headers)
            return json.loads(rsp.text)
        except Exception:
            pass
        body = json.dumps(data).encode() if data is not None else None
        last = None
        for _ in range(3):
            try:
                req = urllib.request.Request(BASE + path, data=body, headers=headers,
                                             method="POST" if data is not None else "GET")
                with urllib.request.urlopen(req, timeout=20) as r:
                    return json.loads(r.read().decode())
            except Exception as e:
                last = e
                raw = getattr(e, "partial", b"")
                if raw:
                    try:
                        return json.loads(raw.decode())
                    except Exception:
                        pass
        raise last

    def _item(self, v):
        cover = v.get("cover") or ""
        if cover.startswith("/"):
            cover = "https://pic.efzstic.cn" + cover
        ec = v.get("episode_count") or 1
        return {"vod_id": str(v.get("id")), "vod_name": v.get("title") or "",
                "vod_pic": cover, "vod_remarks": ("共%s集" % ec) if ec > 1 else ""}

    def _list(self, path, pg):
        d = self._req(path).get("data") or {}
        items = d.get("items") or []
        pag = d.get("pagination") or {}
        total = pag.get("total", d.get("total", len(items)))
        pages = pag.get("pages", pg + (1 if items else 0))
        return {"list": [self._item(v) for v in items], "page": pg,
                "pagecount": pages, "limit": len(items), "total": total}

    def homeContent(self, filter):
        return {"class": [{"type_name": n, "type_id": t} for n, t in CLASSES]}

    def homeVideoContent(self):
        try:
            return {"list": self._list("/api/home/latest?page=1", 1)["list"]}
        except Exception:
            return {"list": []}

    def categoryContent(self, tid, pg, filter, extend):
        pg = int(pg or 1)
        try:
            if tid == "latest":
                return self._list("/api/home/latest?page=%d" % pg, pg)
            if tid.startswith("tag:"):
                tag = urllib.parse.quote(tid[4:])
                return self._list("/api/videos/tag/%s?page=%d" % (tag, pg), pg)
            return self._list("/api/videos/category/%s?page=%d" % (tid, pg), pg)
        except Exception:
            return {"list": []}

    def detailContent(self, array):
        vid = str(array[0])
        try:
            d = self._req("/api/videos/" + vid).get("data") or {}
            ec = d.get("episode_count") or d.get("total_episodes") or 1
            cover = d.get("cover") or ""
            if cover.startswith("/"):
                cover = "https://pic.efzstic.cn" + cover
            eps = "#".join("第%d集$%s|%d" % (i, vid, i) for i in range(1, int(ec) + 1))
            return {"list": [{"vod_id": vid, "vod_name": d.get("title") or "",
                              "vod_pic": cover, "vod_content": d.get("description") or "",
                              "vod_play_from": "黄果短剧", "vod_play_url": eps}]}
        except Exception:
            return {"list": []}

    def searchContent(self, key, quick, pg="1"):
        try:
            q = urllib.parse.quote(key)
            return self._list("/api/search?q=%s&page=%s" % (q, pg or 1), int(pg or 1))
        except Exception:
            return {"list": []}

    def playerContent(self, flag, id, vipFlags):
        try:
            vid, ep = (id.split("|") + ["1"])[:2]
            r = self._req("/api/videos/%s/episodes/%s/playback" % (vid, ep), {})
            url = ((r.get("data") or {}).get("streams") or {}).get("main", "")
            return {"parse": 0, "playUrl": "", "url": url,
                    "header": {"User-Agent": UA, "Referer": BASE + "/"}}
        except Exception:
            return {"parse": 0, "playUrl": "", "url": ""}

def get_spider():
    return Spider()
