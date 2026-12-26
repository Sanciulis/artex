package io.github.sanciulis.artex;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.webkit.JavascriptInterface;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import org.json.JSONObject;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.Arrays;
import java.util.HashSet;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Shows the bundled page and runs a fixed set of artexctl commands as root. */
public class MainActivity extends Activity {
    private static final String PAGE = "file:///android_asset/index.html";
    private static final String CONTROL = "/data/adb/modules/artex/artexctl.sh";
    private static final int MAX_OUTPUT = 512 * 1024;

    /** The page can ask for these and nothing else; values travel on stdin. */
    private static final Set<String> COMMANDS = new HashSet<String>(Arrays.asList(
            "ui-status", "ui-logs", "ui-password", "set", "set-password", "reset-password", "test-llm", "find-ai", "ai-tool",
            "central-status", "central-expose", "central-open", "central-ai", "do central-setup", "do central-start", "do central-stop",
            "do setup", "do rebuild", "do start", "do stop", "do restart"));

    private final ExecutorService worker = Executors.newFixedThreadPool(2);
    private WebView web;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        web = new WebView(this);
        web.setBackgroundColor(0xff0f1720);
        web.getSettings().setJavaScriptEnabled(true);
        web.getSettings().setDomStorageEnabled(true);
        web.getSettings().setAllowContentAccess(false);
        web.getSettings().setBlockNetworkLoads(true);
        web.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, String url) {
                return true;
            }

            @Override
            public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
                if (PAGE.equals(request.getUrl().toString())) return null;
                return new WebResourceResponse("text/plain", "utf-8", new ByteArrayInputStream(new byte[0]));
            }
        });
        web.addJavascriptInterface(new Bridge(), "ArtexNative");
        setContentView(web);
        web.loadUrl(PAGE);
    }

    @Override
    protected void onResume() {
        super.onResume();
        web.onResume();
        web.evaluateJavascript("window.artexVisible && artexVisible(true)", null);
    }

    @Override
    protected void onPause() {
        web.evaluateJavascript("window.artexVisible && artexVisible(false)", null);
        web.onPause();
        super.onPause();
    }

    @Override
    public void onBackPressed() {
        moveTaskToBack(true);
    }

    @Override
    protected void onDestroy() {
        worker.shutdown();
        web.destroy();
        super.onDestroy();
    }

    private void reply(final int id, final int code, final String output) {
        runOnUiThread(new Runnable() {
            @Override
            public void run() {
                if (!isDestroyed()) {
                    web.evaluateJavascript("artexReply(" + id + "," + code + "," + JSONObject.quote(output) + ")", null);
                }
            }
        });
    }

    private void execute(int id, String command, String input) {
        Process process = null;
        try {
            String script = "[ -f " + CONTROL + " ] || exit 90; exec sh " + CONTROL + " " + command;
            process = new ProcessBuilder("su", "-c", script).redirectErrorStream(true).start();
            OutputStream stdin = process.getOutputStream();
            stdin.write(input.getBytes("UTF-8"));
            stdin.close();
            ByteArrayOutputStream collected = new ByteArrayOutputStream();
            InputStream stdout = process.getInputStream();
            byte[] buffer = new byte[8192];
            int count;
            while ((count = stdout.read(buffer)) > 0) {
                if (collected.size() < MAX_OUTPUT) collected.write(buffer, 0, count);
            }
            reply(id, process.waitFor(), collected.toString("UTF-8"));
        } catch (Exception error) {
            // No su binary, or the pipe closed because root was refused.
            reply(id, 91, String.valueOf(error.getMessage()));
        } finally {
            if (process != null) process.destroy();
        }
    }

    private class Bridge {
        @JavascriptInterface
        public void call(final int id, final String command, final String input) {
            if (!COMMANDS.contains(command)) {
                reply(id, 92, "command not allowed");
                return;
            }
            worker.execute(new Runnable() {
                @Override
                public void run() {
                    execute(id, command, input == null ? "" : input);
                }
            });
        }

        @JavascriptInterface
        public void openConsole() {
            try {
                startActivity(new Intent(Intent.ACTION_VIEW, Uri.parse("http://127.0.0.1:8787/")));
            } catch (ActivityNotFoundException ignored) {
                runOnUiThread(new Runnable() {
                    @Override
                    public void run() {
                        web.evaluateJavascript("artexNoBrowser()", null);
                    }
                });
            }
        }

        @JavascriptInterface
        public void copy(String text) {
            ClipboardManager clipboard = (ClipboardManager) getSystemService(Context.CLIPBOARD_SERVICE);
            clipboard.setPrimaryClip(ClipData.newPlainText("ARTEX", text));
        }
    }
}
