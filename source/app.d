module app;

import std.array : join;
import std.stdio : writeln;
import ytdc.platform : APP_VERSION, BINARY_NAME, preferWayland;
import ytdc.ui : YtdcApp;

int main(string[] args) {
    if (args.length == 2 && (args[1] == "--version" || args[1] == "-V")) {
        writeln(BINARY_NAME, " ", APP_VERSION);
        return 0;
    }

    preferWayland();
    string initialQuery = args.length > 1 ? args[1 .. $].join(" ") : "";
    auto app = new YtdcApp(initialQuery);
    return app.run();
}
