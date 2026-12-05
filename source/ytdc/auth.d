module ytdc.auth;

import core.stdc.stdio : rename;
import core.sync.mutex : Mutex;
import core.sys.posix.sys.stat : chmod;
import std.conv : octal, to;
import std.datetime : Clock;
import std.file : exists, getAttributes, mkdirRecurse, readText, remove, write;
import std.functional : toDelegate;
import std.json : JSONException, JSONType, JSONValue, parseJSON;
import std.path : buildPath, dirName;
import std.process : spawnProcess;
import std.regex : ctRegex, matchFirst;
import std.string : indexOf, strip, toStringz;
import std.uri : encodeComponent;
import ytdc.http : defaultHttpPost, encodeForm, HttpPostFn, HttpResponse;
import ytdc.platform : configDir;

/// Base authentication exception.
class AuthException : Exception {
    this(string msg, string file = __FILE__, size_t line = __LINE__) {
        super(msg, file, line);
    }
}

/// Raised when a saved refresh token is rejected and must be discarded.
class InvalidTokenException : AuthException {
    this(string msg, string file = __FILE__, size_t line = __LINE__) {
        super(msg, file, line);
    }
}

/// OAuth2 client ID and secret (defaults to Google's public YouTube TV limited-input client).
struct ClientConfig {
    enum string DEFAULT_CLIENT_ID = "861556708454-d6dlm3lh05idd8npek18k6be8ba3oc68.apps.googleusercontent.com";
    enum string DEFAULT_CLIENT_SECRET = "SboVhoG9s0rNafixCSGGKXAT";

    string clientId;
    string clientSecret;

    static string defaultPath(string baseConfigDir = "") {
        auto dir = baseConfigDir.length > 0 ? baseConfigDir : configDir();
        return buildPath(dir, "oauth-client.json");
    }

    static ClientConfig load(string path = "", string baseConfigDir = "") {
        auto target = path.length > 0 ? path : defaultPath(baseConfigDir);
        if (!exists(target))
            return ClientConfig(DEFAULT_CLIENT_ID, DEFAULT_CLIENT_SECRET);

        SessionStore.assertPrivate(target);
        JSONValue data;
        try {
            data = parseJSON(readText(target));
        } catch (JSONException) {
            throw new AuthException("oauth-client.json is not valid JSON.");
        }

        if (data.type != JSONType.object)
            throw new AuthException("oauth-client.json must be a JSON object.");

        auto idPtr = "client_id" in data;
        auto secPtr = "client_secret" in data;
        auto id = idPtr !is null && idPtr.type == JSONType.string ? idPtr.str.strip : "";
        auto secret = secPtr !is null && secPtr.type == JSONType.string ? secPtr.str.strip : "";
        if (id.length == 0 || secret.length == 0)
            throw new AuthException("oauth-client.json needs a client_id and a client_secret.");

        return ClientConfig(id, secret);
    }
}

/// Stored OAuth token snapshot.
struct TokenSnapshot {
    string accessToken;
    string refreshToken;
    long expiresAt = 0;
    string tokenType = "Bearer";
}

/// Atomic 0600 file persistence for the OAuth session token.
final class SessionStore {
    private string _path;

    this(string path = "", string baseConfigDir = "") {
        if (path.length > 0) {
            _path = path;
        } else {
            auto dir = baseConfigDir.length > 0 ? baseConfigDir : configDir();
            _path = buildPath(dir, "session.json");
        }
    }

    @property string path() const {
        return _path;
    }

    static void assertPrivate(string filePath) {
        if (!exists(filePath))
            return;
        uint mode = getAttributes(filePath);
        if ((mode & octal!77) != 0) {
            throw new AuthException(
                "Refusing to read " ~ filePath ~ " because other users can access it (chmod 600)."
            );
        }
    }

    bool load(out TokenSnapshot snapshot) {
        if (!exists(_path))
            return false;

        assertPrivate(_path);
        JSONValue data;
        try {
            data = parseJSON(readText(_path));
        } catch (JSONException) {
            throw new AuthException("Saved session.json is corrupted.");
        }

        if (data.type != JSONType.object)
            throw new AuthException("Saved session.json is invalid.");

        if (auto p = "access_token" in data)
            if (p.type == JSONType.string)
                snapshot.accessToken = p.str;
        if (auto p = "refresh_token" in data)
            if (p.type == JSONType.string)
                snapshot.refreshToken = p.str;
        if (auto p = "expires_at" in data) {
            if (p.type == JSONType.integer)
                snapshot.expiresAt = p.integer;
            else if (p.type == JSONType.uinteger)
                snapshot.expiresAt = cast(long) p.uinteger;
        }
        if (auto p = "token_type" in data)
            if (p.type == JSONType.string && p.str.length > 0)
                snapshot.tokenType = p.str;

        return snapshot.refreshToken.length > 0;
    }

    void save(const TokenSnapshot snapshot) {
        auto dir = dirName(_path);
        if (!exists(dir))
            mkdirRecurse(dir);

        JSONValue obj = JSONValue([
            "access_token": JSONValue(snapshot.accessToken),
            "refresh_token": JSONValue(snapshot.refreshToken),
            "expires_at": JSONValue(snapshot.expiresAt),
            "token_type": JSONValue(snapshot.tokenType.length > 0 ? snapshot.tokenType : "Bearer"),
        ]);

        auto tmpPath = _path ~ ".tmp";
        write(tmpPath, obj.toPrettyString() ~ "\n");
        chmod(tmpPath.toStringz, octal!600);
        if (rename(tmpPath.toStringz, _path.toStringz) != 0)
            throw new AuthException("Failed to save session.json.");
    }

    void clear() {
        if (exists(_path))
            remove(_path);
    }
}

/// Device-code prompt returned by Google's OAuth2 device endpoint.
struct DevicePrompt {
    string userCode;
    string verificationUrl;
    string deviceCode;
    long expiresIn = 1800;
    long interval = 5;
}

enum PollOutcome {
    pending,
    slowDown,
    success,
}

struct PollResult {
    PollOutcome outcome;
    TokenSnapshot token;
}

/// Google's OAuth2 device-code grant (the password is entered in the browser on Google's site).
final class DeviceFlow {
    enum string DEVICE_URL = "https://oauth2.googleapis.com/device/code";
    enum string TOKEN_URL = "https://oauth2.googleapis.com/token";
    enum string SCOPE = "https://www.googleapis.com/auth/youtube";
    enum string GRANT = "urn:ietf:params:oauth:grant-type:device_code";
    private static immutable userCodePattern = ctRegex!`^[A-Za-z0-9-]{4,32}$`;

    private ClientConfig _client;
    private HttpPostFn _httpPost;
    private long delegate() _clock;

    this(
        ClientConfig client = ClientConfig.load(),
        HttpPostFn httpPost = null,
        long delegate() clock = null
    ) {
        _client = client;
        _httpPost = httpPost !is null ? httpPost : toDelegate(&defaultHttpPost);
        _clock = clock !is null ? clock : () => Clock.currTime.toUnixTime();
    }

    static bool allowedUrl(string url) {
        if (url.length < 9 || url[0 .. 8] != "https://")
            return false;
        auto rest = url[8 .. $];
        auto slash = rest.indexOf('/');
        auto host = slash >= 0 ? rest[0 .. slash] : rest;
        auto q = host.indexOf('?');
        if (q >= 0)
            host = host[0 .. q];
        return host == "www.google.com" || host == "accounts.google.com";
    }

    static string buildVerificationUrl(string baseUrl, string userCode) {
        if (!allowedUrl(baseUrl) || matchFirst(userCode, userCodePattern).empty)
            return "";

        auto sep = baseUrl.indexOf('?') >= 0 ? "&" : "?";
        return baseUrl ~ sep ~ "user_code=" ~ encodeComponent(userCode);
    }

    DevicePrompt start() {
        auto body = postForm(DEVICE_URL, [
            "client_id": _client.clientId,
            "scope": SCOPE,
        ]);

        auto userCode = getString(body, "user_code");
        auto rawUrl = getString(body, "verification_url");
        auto url = buildVerificationUrl(rawUrl, userCode);
        auto deviceCode = getString(body, "device_code");
        if (url.length == 0 || deviceCode.length == 0)
            throw new AuthException("Google returned an unexpected sign-in page.");

        long expiresIn = getLong(body, "expires_in", 1800);
        long interval = getLong(body, "interval", 5);
        if (interval < 5)
            interval = 5;

        return DevicePrompt(userCode, url, deviceCode, expiresIn, interval);
    }

    PollResult poll(const DevicePrompt prompt) {
        auto body = postForm(TOKEN_URL, [
            "client_id": _client.clientId,
            "client_secret": _client.clientSecret,
            "device_code": prompt.deviceCode,
            "grant_type": GRANT,
        ]);

        auto err = getString(body, "error");
        if (err == "slow_down")
            return PollResult(PollOutcome.slowDown);
        if (err == "authorization_pending")
            return PollResult(PollOutcome.pending);

        return PollResult(PollOutcome.success, tokenFrom(body, ""));
    }

    TokenSnapshot refresh(string refreshToken) {
        auto body = postForm(TOKEN_URL, [
            "client_id": _client.clientId,
            "client_secret": _client.clientSecret,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token",
        ]);
        return tokenFrom(body, refreshToken);
    }

    bool openBrowser(string url) {
        if (!allowedUrl(url))
            return false;
        try {
            spawnProcess(["xdg-open", url]);
            return true;
        } catch (Exception) {
            return false;
        }
    }

    private TokenSnapshot tokenFrom(const JSONValue body, string fallbackRefresh) {
        auto err = getString(body, "error");
        if (err.length > 0) {
            auto msg = safeOAuthError(err);
            if (err == "invalid_grant")
                throw new InvalidTokenException(msg);
            throw new AuthException(msg);
        }

        auto access = getString(body, "access_token");
        auto refresh = getString(body, "refresh_token");
        if (refresh.length == 0)
            refresh = fallbackRefresh;
        if (access.length == 0 || refresh.length == 0)
            throw new AuthException("Google did not return a sign-in token.");

        auto tokenType = getString(body, "token_type");
        if (tokenType.length == 0)
            tokenType = "Bearer";

        long expiresIn = getLong(body, "expires_in", 3600);
        return TokenSnapshot(access, refresh, _clock() + expiresIn, tokenType);
    }

    private static string safeOAuthError(string code) {
        switch (code) {
            case "access_denied":
                return "Google sign-in was cancelled.";
            case "expired_token":
                return "That sign-in code expired. Try again.";
            case "invalid_grant":
                return "The saved sign-in is no longer valid.";
            case "invalid_client":
                return "Google rejected the sign-in client. Add oauth-client.json in the config folder.";
            case "unauthorized_client":
                return "Google rejected the sign-in client.";
            default:
                return "Google sign-in failed.";
        }
    }

    private JSONValue postForm(string url, const(string[string]) fields) {
        HttpResponse resp;
        try {
            resp = _httpPost(url, encodeForm(fields), [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json",
            ]);
        } catch (Exception) {
            throw new AuthException("Could not reach Google to sign in.");
        }

        JSONValue parsed;
        try {
            parsed = parseJSON(resp.body);
        } catch (JSONException) {
            throw new AuthException("Google sign-in failed.");
        }

        if (parsed.type != JSONType.object)
            throw new AuthException("Google sign-in failed.");

        if ((resp.statusCode >= 200 && resp.statusCode <= 299) || getString(parsed, "error").length > 0)
            return parsed;

        throw new AuthException("Google sign-in failed.");
    }
}

/// Thread-safe in-memory view of the saved sign-in that refreshes expired access tokens automatically.
final class AuthSession {
    private SessionStore _store;
    private DeviceFlow _refresher;
    private long delegate() _clock;
    private TokenSnapshot _token;
    private string _warning;
    private Mutex _mutex;

    this(
        SessionStore store = null,
        DeviceFlow refresher = null,
        long delegate() clock = null
    ) {
        _store = store;
        _refresher = refresher;
        _clock = clock !is null ? clock : () => Clock.currTime.toUnixTime();
        _mutex = new Mutex();
        _token.tokenType = "Bearer";

        if (_store !is null) {
            try {
                _store.load(_token);
            } catch (AuthException e) {
                _warning = e.msg;
            }
        }
    }

    @property string warning() {
        synchronized (_mutex) {
            return _warning;
        }
    }

    bool signedIn() {
        synchronized (_mutex) {
            return _token.refreshToken.length > 0;
        }
    }

    string authorizationHeader() {
        synchronized (_mutex) {
            if (_token.refreshToken.length == 0)
                return "";

            refreshIfNeeded();
            if (_token.accessToken.length == 0)
                return "";

            auto type = _token.tokenType.length > 0 ? _token.tokenType : "Bearer";
            return type ~ " " ~ _token.accessToken;
        }
    }

    void storeToken(const TokenSnapshot token) {
        synchronized (_mutex) {
            apply(token);
            _warning = "";
            if (_store !is null)
                _store.save(_token);
        }
    }

    void clear() {
        synchronized (_mutex) {
            _token = TokenSnapshot.init;
            _token.tokenType = "Bearer";
            if (_store !is null)
                _store.clear();
        }
    }

    private void refreshIfNeeded() {
        if (_token.expiresAt - _clock() >= 60)
            return;
        if (_refresher is null)
            throw new AuthException("The saved sign-in cannot be refreshed.");

        try {
            auto refreshed = _refresher.refresh(_token.refreshToken);
            apply(refreshed);
            if (_store !is null)
                _store.save(_token);
        } catch (InvalidTokenException e) {
            _token = TokenSnapshot.init;
            _token.tokenType = "Bearer";
            if (_store !is null)
                _store.clear();
            throw e;
        }
    }

    private void apply(const TokenSnapshot token) {
        _token.accessToken = token.accessToken;
        if (token.refreshToken.length > 0)
            _token.refreshToken = token.refreshToken;
        _token.expiresAt = token.expiresAt;
        if (token.tokenType.length > 0)
            _token.tokenType = token.tokenType;
    }
}

private string getString(const JSONValue obj, string key) {
    if (obj.type != JSONType.object)
        return "";
    auto ptr = key in obj;
    if (ptr !is null && ptr.type == JSONType.string)
        return ptr.str;
    return "";
}

private long getLong(const JSONValue obj, string key, long fallback) {
    if (obj.type != JSONType.object)
        return fallback;
    auto ptr = key in obj;
    if (ptr is null)
        return fallback;
    if (ptr.type == JSONType.integer)
        return ptr.integer;
    if (ptr.type == JSONType.uinteger)
        return cast(long) ptr.uinteger;
    return fallback;
}
