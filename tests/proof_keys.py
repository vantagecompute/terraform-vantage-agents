#!/usr/bin/env python3
"""A stand-in for the Vantage realm's signing keys. Test use only.

Usage:
  proof_keys.py keys DIR NAME...           create DIR/NAME.pem for each (once); print their JWKS
  proof_keys.py token DIR NAME USER [KID]  print an RS256 token for USER signed with DIR/NAME.pem,
                                           naming key KID (default NAME), shaped like Keycloak's
"""
import base64, json, os, subprocess, sys, time
def b64(b): return base64.urlsafe_b64encode(b).rstrip(b"=").decode()
cmd, d = sys.argv[1], sys.argv[2]
if cmd == "keys":
    keys = []
    for name in sys.argv[3:]:
        pem = os.path.join(d, name + ".pem")
        if not os.path.exists(pem):
            subprocess.run(["openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", pem], check=True, capture_output=True)
        mod = subprocess.run(["openssl", "rsa", "-in", pem, "-noout", "-modulus"], check=True, capture_output=True, text=True).stdout.strip().split("=", 1)[1]
        keys.append({"kid": name, "kty": "RSA", "alg": "RS256", "use": "sig", "n": b64(bytes.fromhex(mod)), "e": "AQAB"})
    # Keycloak also lists an encryption key, which Slurm must skip.
    keys.append({"kid": "enc-key", "kty": "RSA", "alg": "RSA-OAEP", "use": "enc", "n": keys[0]["n"], "e": "AQAB"})
    print(json.dumps({"keys": keys}))
else:
    name, user = sys.argv[3], sys.argv[4]
    kid = sys.argv[5] if len(sys.argv) > 5 else name
    now = int(time.time())
    head = b64(json.dumps({"alg": "RS256", "typ": "JWT", "kid": kid}).encode())
    body = b64(json.dumps({"iss": "http://127.0.0.1:8099/realms/vantage", "preferred_username": user, "sub": "f00d", "iat": now, "exp": now + 900}).encode())
    sig = subprocess.run(["openssl", "dgst", "-sha256", "-sign", os.path.join(d, name + ".pem")], input=f"{head}.{body}".encode(), check=True, capture_output=True).stdout
    print(f"{head}.{body}.{b64(sig)}")
