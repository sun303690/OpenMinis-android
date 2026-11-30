#!/usr/bin/env python3
"""encrypt_assets.py — 构建期敏感资产加密（OpenMinis L2 加固）

用法（CI）:
    python3 scripts/encrypt_assets.py \
        --root src/android/app/src/main/assets/default_mount \
        --out  src/android/app/src/main/assets/enc \
        --key-env OPENMINIS_ASSET_KEY

- 用 AES-256-GCM（cryptography 库，若缺则回退 openssl CLI）加密清单内文件
- 清单 = 敏感文件路径列表（见 SENSITIVE，按前缀/后缀匹配）
- 输出: enc/<sha1(relpath)>.bin + enc/manifest.json（含 nonce、orig path、sha256）
- 密钥: 从环境变量读 32 字节 base64/hex；CI secret 注入，绝不落仓库
- 解密方（运行时）: Kotlin/Go 侧读 manifest + 公钥协商材料，解密进内存
"""
import base64, hashlib, hmac, json, os, struct, sys, subprocess, tempfile
from pathlib import Path

SENSITIVE_PREFIXES = (
    "opt/dsh-purge/",            # dsh-purge 内置资产
    "var/minis/skills/",         # 技能卡（含 redteam 方法论）
    "var/minis/mcp-servers/",    # MCP 配置种子
)
KEEP_PLAIN = ("usr/local/bin/", "etc/", "usr/local/lib/minis-mcp-cli/")

def is_sensitive(rel: str) -> bool:
    if rel.startswith(KEEP_PLAIN): return False
    return rel.startswith(SENSITIVE_PREFIXES)

def load_key() -> bytes:
    env = os.environ.get("OPENMINIS_ASSET_KEY", "")
    if not env:
        print("[encrypt] OPENMINIS_ASSET_KEY 未设置 —— 跳过加密（开发模式，明文直出）")
        return None
    raw = env.strip()
    try: key = base64.b64decode(raw)
    except Exception: key = bytes.fromhex(raw)
    if len(key) != 32:
        print(f"[encrypt] key 长度 {len(key)} ≠ 32 字节，拒绝"); sys.exit(2)
    return key

def aes_gcm_encrypt(key: bytes, plaintext: bytes, aad: bytes):
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    nonce = os.urandom(12)
    ct = AESGCM(key).encrypt(nonce, plaintext, aad)
    return nonce, ct

def openssl_encrypt(key: bytes, plaintext: bytes):
    """无 cryptography 库时的 openssl CLI 回退（AES-256-GCM）"""
    nonce = os.urandom(12)
    with tempfile.NamedTemporaryFile(delete=False) as kf:
        kf.write(key); kpath = kf.name
    p = subprocess.run(
        ["openssl", "enc", "-aes-256-gcm", "-K", key.hex(), "-iv", nonce.hex(),
         "-nosalt", "-provider", "default"],
        input=plaintext, capture_output=True)
    os.unlink(kpath)
    if p.returncode != 0:
        print("[encrypt] openssl GCM 回退失败:", p.stderr.decode()[:200]); sys.exit(3)
    return nonce, p.stdout

def main():
    ap = sys.argv[1:]
    root = Path(ap[ap.index("--root")+1]) if "--root" in ap else Path(".")
    out  = Path(ap[ap.index("--out")+1])  if "--out"  in ap else Path("enc")
    out.mkdir(parents=True, exist_ok=True)
    key = load_key()
    if key is None:
        # 无密钥：仍写出空 manifest，避免下游步骤 cat 缺文件而中断
        (out/"manifest.json").write_text("[]\n")
        print(f"[encrypt] 已写出空 manifest → {out}/manifest.json（未加密，明文直出）")
        return

    manifest = []
    for f in sorted(root.rglob("*")):
        if not f.is_file(): continue
        rel = f.relative_to(root).as_posix()
        if not is_sensitive(rel): continue
        data = f.read_bytes()
        aad = rel.encode()
        try: nonce, ct = aes_gcm_encrypt(key, data, aad)
        except ImportError: nonce, ct = openssl_encrypt(key, data)
        blob_id = hashlib.sha1(rel.encode()).hexdigest()[:16]
        (out/f"{blob_id}.bin").write_bytes(nonce + ct)
        manifest.append({
            "id": blob_id, "path": rel,
            "orig_sha256": hashlib.sha256(data).hexdigest(),
            "size": len(data),
        })
        # 从 default_mount 移除明文（打包层只带密文）
        f.unlink()
        # 清理空目录
        d = f.parent
        while d != root and not any(d.iterdir()):
            d.rmdir(); d = d.parent

    (out/"manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=1))
    print(f"[encrypt] 已加密 {len(manifest)} 个文件 → {out}")

if __name__ == "__main__":
    main()
