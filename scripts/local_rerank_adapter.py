"""本地开发用 rerank 适配器：把 Ollama embedding 包装成 /v1/rerank 接口。

场景：项目默认走硅基流动的 bge-reranker-v2-m3，但当前机器只有 DeepSeek 的 key
（只提供 chat，没有 embed/rerank）。本脚本用本机 Ollama 的 qwen3-embedding 做
余弦相似度精排，接口形状与 Jina / Cohere / 硅基流动一致，应用侧代码零改动。

注意：这是**本地环境替身**，不是课程里的 cross-encoder 精排；正式环境请把
.env 的 EMBED_* / RERANK_* 指回硅基流动，并按 Makefile 起正常服务。

启动：
    uv run python scripts/local_rerank_adapter.py
监听：127.0.0.1:8111，端点 POST /v1/rerank、GET /healthz
"""
from __future__ import annotations

import math
import os

import httpx
from fastapi import FastAPI
from fastapi.responses import JSONResponse
import uvicorn

OLLAMA_URL = os.environ.get("LOCAL_EMBED_URL", "http://127.0.0.1:11435/v1")
OLLAMA_MODEL = os.environ.get("LOCAL_EMBED_MODEL", "qwen3-embedding:0.6b")
PORT = int(os.environ.get("LOCAL_RERANK_PORT", "8111"))

app = FastAPI(title="local rerank adapter")


def _cos(a: list[float], b: list[float]) -> float:
    dot = sum(x * y for x, y in zip(a, b))
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(y * y for y in b))
    if not na or not nb:
        return 0.0
    return dot / (na * nb)


@app.get("/healthz")
async def healthz():
    return {"status": "ok", "embed": OLLAMA_URL, "model": OLLAMA_MODEL}


@app.post("/v1/rerank")
async def rerank(payload: dict):
    query = payload.get("query", "")
    docs = payload.get("documents") or []
    top_n = int(payload.get("top_n") or len(docs))
    if not docs:
        return {"results": []}

    try:
        async with httpx.AsyncClient() as c:
            resp = await c.post(
                OLLAMA_URL.rstrip("/") + "/embeddings",
                json={"model": OLLAMA_MODEL, "input": [query, *docs]},
                timeout=120,
            )
        resp.raise_for_status()
        vectors = [d["embedding"] for d in resp.json()["data"]]
    except Exception as exc:  # 本地适配器：失败给明确错误，别静默降级
        return JSONResponse(
            status_code=502, content={"error": f"local embed failed: {exc}"})

    qv = vectors[0]
    scored = [
        {"index": i, "relevance_score": round(_cos(qv, vec), 6)}
        for i, vec in enumerate(vectors[1:])
    ]
    scored.sort(key=lambda r: r["relevance_score"], reverse=True)
    return {"results": scored[:top_n]}


if __name__ == "__main__":
    uvicorn.run(app, host="127.0.0.1", port=PORT, log_level="warning")
