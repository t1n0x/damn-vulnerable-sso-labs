import os
from flask import Flask, redirect, url_for
from flask_oidc import OpenIDConnect

app = Flask(__name__)
app.secret_key = os.environ.get("FLASK_SECRET_KEY", os.urandom(24).hex())

app.config.update({
    "OIDC_CLIENT_SECRETS": "client_secrets.json",
    "OIDC_SCOPES": ["openid", "email", "profile"],
    "OIDC_INTROSPECTION_AUTH_METHOD": "client_secret_post",
    "OIDC_VERIFY_SSL": os.environ.get("OIDC_VERIFY_SSL", "false").lower() == "true",
    "OIDC_ID_TOKEN_COOKIE_SECURE": False,
    "OIDC_COOKIE_SECURE": False,
})

oidc = OpenIDConnect(app)

@app.route("/")
def index():
    if oidc.user_loggedin:
        email = oidc.user_getfield("email") or oidc.user_getfield("preferred_username")
        return f"Monitoring App: hello, {email}! <br><a href='/logout'>Logout</a>"
    return "Not logged in. <a href='/login'>Login via Keycloak</a>"

@app.route("/login")
@oidc.require_login
def login():
    return redirect(url_for("index"))

@app.route("/logout")
def logout():
    oidc.logout()
    return redirect(url_for("index"))

if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000)
