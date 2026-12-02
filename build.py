"""独立构建 Hub 公共资源包，不读取游戏脚本或相邻仓库。"""
import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
from urllib.parse import urlsplit

ROOT = Path(__file__).resolve().parent
DEFAULT_API_URL = "https://www.zldelf.cloud/api"
DEFAULT_FALLBACK_API_URL = "https://edge.zldelf.cloud"
DEFAULT_DEV_CLIENT_KEY_ID = "hub-dev-local"
DEFAULT_DEV_CLIENT_PEPPER = "dev-only-hub-client-pepper-not-for-production-0000"
PROMETHEUS_COMMIT = "a98c50165f2a53f6d765a82eee60dfea53803445"
PUBLIC_ASSETS = ("loader.lua", "keys.html", "keys.js", "keys.css")
CLIENT_KEY_ID_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")


def lua_literal(text):
    equals = ""
    while "]" + equals + "]" in text:
        equals += "="
    return "[" + equals + "[" + text + "]" + equals + "]"


def api_url(value):
    parsed = urlsplit(value)
    port = parsed.port
    if (parsed.scheme != "https" or not parsed.hostname or parsed.username
            or parsed.password or parsed.query or parsed.fragment
            or port == 0 or any(c.isspace() for c in value)):
        raise ValueError("API 地址应为不含凭据、查询参数的 HTTPS 地址")
    if parsed.path.rstrip("/") not in ("", "/api"):
        raise ValueError("API 地址仅支持域名根地址或 /api 前缀")
    return f"{parsed.scheme}://{parsed.netloc}"


def obfuscate(loader, tool, lua):
    tool = Path(tool).resolve()
    revision = subprocess.check_output(["git", "-C", str(tool), "rev-parse", "HEAD"], text=True).strip()
    dirty = subprocess.check_output(["git", "-C", str(tool), "status", "--porcelain"], text=True).strip()
    if revision != PROMETHEUS_COMMIT or dirty:
        raise ValueError("混淆器须为指定提交且工作区保持干净")
    generated = loader.with_name(".loader.obfuscated.lua")
    subprocess.run([
        lua, str(tool / "cli.lua"), "--config", str(ROOT / "obfuscate.lua"),
        "--out", str(generated), str(loader),
    ], check=True, capture_output=True, timeout=120)
    if not generated.is_file() or not 1 <= generated.stat().st_size <= 2 * 1024 * 1024:
        raise ValueError("混淆产物缺失或大小异常")
    generated.replace(loader)


def resolve_client_credentials(client_key_id=None, client_pepper=None, require_production=False):
    key_id = (client_key_id if client_key_id is not None else os.environ.get("HUB_CLIENT_KEY_ID", "")).strip()
    pepper = (client_pepper if client_pepper is not None else os.environ.get("HUB_CLIENT_PEPPER", "")).strip()
    if not key_id and not pepper and not require_production:
        return DEFAULT_DEV_CLIENT_KEY_ID, DEFAULT_DEV_CLIENT_PEPPER
    if not key_id or not CLIENT_KEY_ID_RE.fullmatch(key_id):
        raise ValueError("客户端密钥标识（HUB_CLIENT_KEY_ID）格式无效，仅允许 1-64 位字母数字及 ._-")
    if len(pepper.encode("utf-8")) < 32:
        raise ValueError("客户端签名密钥（HUB_CLIENT_PEPPER）长度至少为 32 字节")
    if require_production and (key_id == DEFAULT_DEV_CLIENT_KEY_ID or pepper == DEFAULT_DEV_CLIENT_PEPPER):
        raise ValueError("正式混淆构建禁止使用默认开发密钥")
    return key_id, pepper


def build(api, output, prometheus_dir=None, lua="lua5.1", fallback_api=None,
          client_key_id=None, client_pepper=None):
    api = api_url(api)
    if fallback_api is None:
        fallback_api = DEFAULT_FALLBACK_API_URL if api == api_url(DEFAULT_API_URL) else ""
    fallback = api_url(fallback_api) if fallback_api else ""
    if fallback == api:
        fallback = ""
    key_id, pepper = resolve_client_credentials(
        client_key_id, client_pepper, require_production=(prometheus_dir is not None),
    )
    output = Path(output).resolve()
    if output.exists():
        raise ValueError("发布目录已存在，请使用新目录，保留旧版本用于回滚")
    version = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,40}", version):
        raise ValueError("Hub 版本格式错误")
    output.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix=".zp-hub-", dir=output.parent))
    try:
        crypto = (ROOT / "src/crypto.lua").read_text(encoding="utf-8")
        runtime = (ROOT / "src/runtime.lua").read_text(encoding="utf-8")
        client = (ROOT / "src/client.lua").read_text(encoding="utf-8")
        fallback_line = ("\nlocal FALLBACK_API = " + lua_literal(fallback)) if fallback else ""
        loader = ("-- 国内 Hub，构建版本 " + version + "\nlocal API = " + lua_literal(api)
                  + fallback_line
                  + "\nlocal CLIENT_KEY_ID = " + lua_literal(key_id)
                  + "\nlocal CLIENT_PEPPER = " + lua_literal(pepper)
                  + "\nlocal Crypto = (function()\n" + crypto + "\nend)()"
                  + "\nlocal Runtime = (function()\n" + runtime + "\nend)()\n" + client)
        (staging / "loader.lua").write_text(loader, encoding="utf-8")
        if prometheus_dir is not None:
            obfuscate(staging / "loader.lua", prometheus_dir, lua)
        for asset in PUBLIC_ASSETS[1:]:
            shutil.copyfile(ROOT / "src" / asset, staging / asset)
        metadata = {"version": version, "api": api, "clientKeyId": key_id, "protocol": 2, "files": {}}
        if fallback:
            metadata["fallbackApi"] = fallback
        for asset in PUBLIC_ASSETS:
            body = (staging / asset).read_bytes()
            limit = 2 * 1024 * 1024 if asset == "loader.lua" else 100 * 1024
            if not body or len(body) > limit:
                raise ValueError("Hub 公共资源大小异常")
            body.decode("utf-8")
            metadata["files"][asset] = hashlib.sha256(body).hexdigest()
        (staging / "hub.json").write_text(json.dumps(metadata, ensure_ascii=False, indent=2), encoding="utf-8")
        staging.rename(output)
        return metadata
    except BaseException:
        shutil.rmtree(staging, ignore_errors=True)
        raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--api-url", default=DEFAULT_API_URL)
    parser.add_argument("--fallback-api-url", help="海外备用入口；自定义主 API 默认不启用备用")
    parser.add_argument("--client-key-id", default=None, help="Protocol v2 客户端密钥标识（也可由 HUB_CLIENT_KEY_ID 提供）")
    parser.add_argument("--client-pepper", default=None, help="Protocol v2 客户端签名密钥（也可由 HUB_CLIENT_PEPPER 提供）")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--prometheus-dir", type=Path)
    parser.add_argument("--lua-bin", default="lua5.1")
    args = parser.parse_args()
    try:
        metadata = build(args.api_url, args.output, args.prometheus_dir, args.lua_bin, args.fallback_api_url,
                         args.client_key_id, args.client_pepper)
        print(f"Hub {metadata['version']} 已构建：{args.output.resolve()}")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        parser.exit(1, f"构建失败：{error}\n")
