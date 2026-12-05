module app;

import std.array : join;
import ytdc.platform : preferWayland;
import ytdc.ui : YtdcApp;

int main(string[] args) {
    preferWayland();
    string initialQuery = args.length > 1 ? args[1 .. $].join(" ") : "";
    auto app = new YtdcApp(initialQuery);
    return app.run();
}
