package app.holebridge.holebridge.webview

import android.app.Activity
import android.os.Bundle
import android.widget.LinearLayout

/** An empty activity whose layout the instrumented WebView shim test fills with WebViews. Debug builds only. */
class WebViewTestActivity : Activity() {
    lateinit var root: LinearLayout
        private set

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        root = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        setContentView(root)
    }
}
