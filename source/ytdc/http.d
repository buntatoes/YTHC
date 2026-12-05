module ytdc.http;

import core.time : seconds;
import std.conv : to;
import std.net.curl : HTTP;
import std.uri : encodeComponent;

/// Result of an HTTP request.
struct HttpResponse {
    ushort statusCode;
    string body;
    string statusMessage;
}

/// Result of a binary HTTP GET request.
struct HttpBytesResponse {
    ushort statusCode;
    immutable(ubyte)[] bytes;
}

/// Injectable HTTP POST delegate for deterministic unit testing.
alias HttpPostFn = HttpResponse delegate(string url, string bodyData, const(string[string]) headers);

/// Injectable binary HTTP GET delegate for deterministic unit testing.
alias HttpGetFn = HttpBytesResponse delegate(string url);

/// Encodes key-value form pairs as application/x-www-form-urlencoded.
string encodeForm(const(string[string]) fields) {
    string[] parts;
    foreach (k, v; fields)
        parts ~= encodeComponent(k) ~ "=" ~ encodeComponent(v);
    if (parts.length == 0)
        return "";

    string result = parts[0];
    foreach (part; parts[1 .. $])
        result ~= "&" ~ part;
    return result;
}

/// Performs an HTTP POST using libcurl without throwing on non-2xx HTTP statuses.
HttpResponse defaultHttpPost(string url, string bodyData, const(string[string]) headers) {
    auto client = HTTP(url);
    client.connectTimeout = seconds(8);
    client.operationTimeout = seconds(15);
    client.method = HTTP.Method.post;

    string contentType = "application/json";
    foreach (k, v; headers) {
        if (k == "Content-Type")
            contentType = v;
        else
            client.addRequestHeader(k, v);
    }

    client.setPostData(bodyData, contentType);

    ubyte[] buf;
    client.onReceive = (ubyte[] data) {
        buf ~= data;
        return data.length;
    };

    client.perform();

    return HttpResponse(
        client.statusLine.code,
        cast(string) buf.idup,
        client.statusLine.reason.length > 0 ? client.statusLine.reason : to!string(client.statusLine.code)
    );
}

/// Performs an HTTP GET returning raw response bytes via libcurl.
HttpBytesResponse defaultHttpGet(string url) {
    auto client = HTTP(url);
    client.connectTimeout = seconds(5);
    client.operationTimeout = seconds(10);
    client.method = HTTP.Method.get;

    ubyte[] buf;
    client.onReceive = (ubyte[] data) {
        buf ~= data;
        return data.length;
    };

    client.perform();
    return HttpBytesResponse(client.statusLine.code, buf.idup);
}
