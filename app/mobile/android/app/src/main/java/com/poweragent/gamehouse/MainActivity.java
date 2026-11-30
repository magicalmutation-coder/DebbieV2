// mobile/android/app/src/main/java/com/poweragent/gamehouse/MainActivity.java
//
// Game House for Android: a thin shell around the guest client at /play/. It is
// deliberately not a second game engine - the host owns the rules, the table state
// and the chat; this app is the screen, the saved seat link and the share sheet.
package com.poweragent.gamehouse;

import android.app.Activity;
import android.content.Intent;
import android.content.SharedPreferences;
import android.graphics.Color;
import android.net.Uri;
import android.os.Bundle;
import android.view.View;
import android.view.ViewGroup;
import android.webkit.WebResourceRequest;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import android.widget.Toast;

public class MainActivity extends Activity {
    private static final String PREFS = "gamehouse";
    private static final String KEY_LINK = "link";
    private WebView web;
    private LinearLayout setup;
    private TextView title;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        buildUi();
        String incoming = linkFromIntent(getIntent());
        String saved = prefs().getString(KEY_LINK, "");
        if (incoming != null && !incoming.isEmpty()) {
            openLink(incoming);
        } else if (saved != null && !saved.isEmpty()) {
            openLink(saved);
        } else {
            showSetup();
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        String link = linkFromIntent(intent);
        if (link != null && !link.isEmpty()) openLink(link);
    }

    private SharedPreferences prefs() {
        return getSharedPreferences(PREFS, MODE_PRIVATE);
    }

    private void buildUi() {
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(Color.rgb(11, 18, 32));

        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setBackgroundColor(Color.rgb(11, 18, 32));
        bar.setPadding(24, 18, 12, 12);

        title = new TextView(this);
        title.setText("Game House");
        title.setTextColor(Color.rgb(207, 228, 255));
        title.setTextSize(15);
        title.setTypeface(null, android.graphics.Typeface.BOLD);
        title.setLayoutParams(new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        bar.addView(title);

        bar.addView(barButton("↻", v -> { if (web != null) web.reload(); }));
        bar.addView(barButton("Share", v -> share()));
        bar.addView(barButton("Table", v -> { showSetup(); }));
        root.addView(bar);

        web = new WebView(this);
        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setLoadWithOverviewMode(true);
        s.setUseWideViewPort(true);
        s.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        s.setUserAgentString(s.getUserAgentString() + " GameHouseApp/1");
        web.setBackgroundColor(Color.rgb(11, 18, 32));
        web.setWebViewClient(new WebViewClient() {
            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                Uri u = request.getUrl();
                String host = u.getHost() == null ? "" : u.getHost().toLowerCase();
                String scheme = u.getScheme() == null ? "" : u.getScheme().toLowerCase();
                if (!scheme.equals("http") && !scheme.equals("https")) {
                    openOutside(u);
                    return true;
                }
                if (host.equals("wa.me") || host.endsWith("whatsapp.com") || host.endsWith("whatsapp.net")) {
                    openOutside(u);
                    return true;
                }
                return false;
            }
        });
        web.setLayoutParams(new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));
        root.addView(web);

        setup = new LinearLayout(this);
        setup.setOrientation(LinearLayout.VERTICAL);
        setup.setPadding(32, 24, 32, 24);
        setup.setBackgroundColor(Color.rgb(11, 18, 32));
        setup.setLayoutParams(new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f));

        TextView heading = new TextView(this);
        heading.setText("Open a table");
        heading.setTextColor(Color.rgb(255, 212, 77));
        heading.setTextSize(20);
        setup.addView(heading);

        TextView help = new TextView(this);
        help.setText("Paste the invite link your host sent you, or the address of the Game House:\n\nhttps://<host>/play/?table=24&key=…");
        help.setTextColor(Color.rgb(159, 176, 204));
        help.setTextSize(13);
        help.setPadding(0, 12, 0, 18);
        setup.addView(help);

        EditText box = new EditText(this);
        box.setId(View.generateViewId());
        box.setHint("https://…/play/?table=…&key=…");
        box.setTextColor(Color.rgb(220, 236, 255));
        box.setHintTextColor(Color.rgb(110, 128, 150));
        box.setSingleLine(false);
        setup.addView(box);

        Button open = new Button(this);
        open.setText("Open the table");
        open.setOnClickListener(v -> openLink(box.getText().toString().trim()));
        setup.addView(open);

        TextView note = new TextView(this);
        note.setText("\nNo account: the invite link is your seat. The host's Game House keeps the rules, the move log and the chat.");
        note.setTextColor(Color.rgb(125, 139, 166));
        note.setTextSize(12);
        setup.addView(note);

        root.addView(setup);
        setContentView(root);
    }

    private Button barButton(String label, View.OnClickListener click) {
        Button b = new Button(this);
        b.setText(label);
        b.setAllCaps(false);
        b.setTextSize(12);
        b.setTextColor(Color.rgb(220, 236, 255));
        b.setBackgroundColor(Color.rgb(20, 48, 74));
        b.setOnClickListener(click);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        lp.setMargins(8, 0, 0, 0);
        b.setLayoutParams(lp);
        return b;
    }

    private void showSetup() {
        if (setup != null) setup.setVisibility(View.VISIBLE);
        if (web != null) web.setVisibility(View.GONE);
        if (title != null) title.setText("Game House");
    }

    private void openLink(String raw) {
        if (raw == null) return;
        String link = raw.trim();
        if (link.isEmpty()) {
            Toast.makeText(this, "Paste the invite link first", Toast.LENGTH_SHORT).show();
            return;
        }
        if (!link.startsWith("http://") && !link.startsWith("https://")) link = "https://" + link;
        Uri u = Uri.parse(link);
        if (u.getHost() == null) {
            Toast.makeText(this, "That does not look like a link", Toast.LENGTH_SHORT).show();
            return;
        }
        // A bare host opens the guest client; a full invite link keeps its table.
        if (u.getPath() == null || u.getPath().equals("") || u.getPath().equals("/")) {
            link = link.replaceAll("/+$", "") + "/play/";
        }
        prefs().edit().putString(KEY_LINK, link).apply();
        setup.setVisibility(View.GONE);
        web.setVisibility(View.VISIBLE);
        web.loadUrl(link);
        if (title != null) title.setText("Game House");
    }

    private void share() {
        String url = web == null ? "" : web.getUrl();
        if (url == null || url.isEmpty()) {
            Toast.makeText(this, "No table open", Toast.LENGTH_SHORT).show();
            return;
        }
        Intent i = new Intent(Intent.ACTION_SEND);
        i.setType("text/plain");
        i.putExtra(Intent.EXTRA_TEXT, url);
        startActivity(Intent.createChooser(i, "Share this table"));
    }

    private void openOutside(Uri u) {
        try {
            startActivity(new Intent(Intent.ACTION_VIEW, u));
        } catch (Exception e) {
            Toast.makeText(this, "No app can open that link", Toast.LENGTH_SHORT).show();
        }
    }

    // Whoever hosts this app may serve the Game House on a LAN address, a TLS name or
    // a Tailscale funnel. A gamehouse:// deep link carries only the table and key, so
    // it is completed against the server this device last used rather than a name
    // baked into the APK.
    private String origin() {
        String saved = prefs().getString(KEY_LINK, null);
        if (saved != null) {
            try {
                Uri u = Uri.parse(saved);
                if (u.getScheme() != null && u.getAuthority() != null) {
                    return u.getScheme() + "://" + u.getAuthority();
                }
            } catch (Exception e) { }
        }
        return "https://agent.example.com";
    }

    private String linkFromIntent(Intent intent) {
        if (intent == null || !Intent.ACTION_VIEW.equals(intent.getAction())) return null;
        Uri data = intent.getData();
        if (data == null) return null;
        if ("gamehouse".equals(data.getScheme())) {
            String table = data.getQueryParameter("table");
            String key = data.getQueryParameter("key");
            if (table == null) return null;
            return origin() + "/play/?table=" + table + (key == null ? "" : "&key=" + key);
        }
        return data.toString();
    }

    @Override
    public void onBackPressed() {
        if (web != null && web.getVisibility() == View.VISIBLE && web.canGoBack()) {
            web.goBack();
            return;
        }
        if (web != null && web.getVisibility() == View.VISIBLE) {
            showSetup();
            return;
        }
        super.onBackPressed();
    }
}
