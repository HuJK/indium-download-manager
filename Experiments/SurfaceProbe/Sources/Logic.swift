import Foundation
import JavaScriptCore

// A JavaScriptCore context used like the plugin's operation logic: parse the message, look at it,
// serialise it again. JavaScriptCore in an app has no JIT on iOS, roughly like QuickJS for this size of work.
final class JSContextBox {
    private let context = JSContext()!
    private let handler: JSValue

    init() {
        context.evaluateScript("""
        var count = 0;
        function handle(s) {
          var m = JSON.parse(s);
          count++;
          m.logicSeq = count;
          return JSON.stringify(m);
        }
        """)
        handler = context.objectForKeyedSubscript("handle")
    }

    func handle(_ json: String) -> String {
        handler.call(withArguments: [json])?.toString() ?? json
    }
}
