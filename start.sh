#!/usr/bin/env bash
# MewHelp 一键启动（本机环境版，不依赖 make）
#
# 与仓库默认方案的差异（都是当前机器环境所迫）：
#   - MySQL 宿主机端口 3307（3306 被本机 MySQL80 占用且无权限停）
#   - S3 用 RustFS 替代已归档下架的 minio/minio 镜像
#   - embed 走本机 Ollama CPU 实例 :11435（DeepSeek key 没有嵌入接口）
#   - rerank 走 scripts/local_rerank_adapter.py :8111（余弦近似，非 cross-encoder）
# 用法：在 Git Bash 里 ./start.sh
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p log data .workbuddy/tmp

echo "== 1/8 检查 .env =="
if [ ! -f .env ]; then
  echo "缺少 .env，请先 cp .env.example .env 并填 CHAT_API_KEY" >&2; exit 1
fi
if ! grep -q '^CHAT_API_KEY=sk-' .env; then
  echo "CHAT_API_KEY 还是占位值" >&2; exit 1
fi
echo ".env OK"

# Docker Desktop 的 CLI/凭据助手不在默认 PATH
export PATH="/c/Users/hao/AppData/Local/Programs/DockerDesktop/resources/bin:$PATH"
export PYTHONUTF8=1

echo "== 2/8 拉起依赖容器（MySQL :3307 + etcd + RustFS + Milvus）=="
docker compose up -d mysql etcd minio milvus-standalone

echo "== 3/8 等 Milvus 就绪 =="
for i in $(seq 1 60); do
  curl -sf http://localhost:9091/healthz >/dev/null 2>&1 && echo "Milvus OK" && break
  sleep 3
  [ "$i" -eq 60 ] && { echo "Milvus 180s 未就绪" >&2; exit 1; }
done

echo "== 4/8 灌种子数据（幂等，可重复跑）=="
docker exec -i mewhelp-mysql mysql --default-character-set=utf8mb4 -uroot -proot mewhelp < sql/ch02-seed.sql
docker exec -i mewhelp-mysql mysql --default-character-set=utf8mb4 -uroot -proot mewhelp < sql/ch03-seed.sql

echo "== 5/8 起 Ollama CPU 嵌入实例（:11435，绕开 CUDA 驱动兼容问题）=="
if ! curl -sf http://127.0.0.1:11435/api/tags >/dev/null 2>&1; then
  CUDA_VISIBLE_DEVICES=-1 OLLAMA_HOST=127.0.0.1:11435 OLLAMA_NUM_PARALLEL=1 \
    nohup ollama serve > .workbuddy/tmp/ollama-cpu.log 2>&1 &
  for i in $(seq 1 30); do
    curl -sf http://127.0.0.1:11435/api/tags >/dev/null 2>&1 && break
    sleep 1
  done
fi
echo "Ollama CPU OK"

echo "== 6/8 起本地 rerank 适配器（:8111）=="
if ! curl -sf http://127.0.0.1:8111/healthz >/dev/null 2>&1; then
  nohup uv run python scripts/local_rerank_adapter.py > .workbuddy/tmp/local-rerank.log 2>&1 &
  for i in $(seq 1 30); do
    curl -sf http://127.0.0.1:8111/healthz >/dev/null 2>&1 && break
    sleep 1
  done
fi
echo "rerank OK"

echo "== 7/8 起两台 MCP Server（:8101 / :8102）=="
if ! curl -sf http://127.0.0.1:8101/mcp >/dev/null 2>&1; then
  nohup uv run python mcp_servers/logistics_server.py > log/mcp-logistics.log 2>&1 &
fi
if ! curl -sf http://127.0.0.1:8102/mcp >/dev/null 2>&1; then
  nohup uv run python mcp_servers/aftersales_server.py > log/mcp-aftersales.log 2>&1 &
fi
sleep 2

echo "== 8/8 起应用（:8000，前台常驻）=="
uv run uvicorn app.main:app --host 127.0.0.1 --port 8000
