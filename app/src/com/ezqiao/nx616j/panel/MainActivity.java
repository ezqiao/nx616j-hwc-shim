package com.ezqiao.nx616j.panel;

import android.app.Activity;
import android.content.Intent;
import android.content.res.Configuration;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Front end for the Nubia X dual-panel switch.
 *
 * The actual work stays in tools/nx_display.sh: this app only ships it (as an
 * asset), copies it to /data/local/tmp with root, runs it, and shows the result.
 * Keeping one implementation means the module and the app can never disagree
 * about which sysfs value or display config means what.
 */
public class MainActivity extends Activity {

    private static final String HELPER = "/data/local/tmp/nx616j_panel.sh";
    private static final String LCD = "/sys/kernel/lcd_enhance/lcd_state";
    private static final String BL = "/sys/class/backlight/panel0-backlight/brightness";

    private static final int BG = 0xFF0D1315;
    private static final int CARD = 0xFF171F22;
    private static final int TEXT = 0xFFEDF4F2;
    private static final int MUTED = 0xFF8FA5A1;
    private static final int ACCENT = 0xFF3FD3BE;
    private static final int ACCENT_TEXT = 0xFF07211D;
    private static final int OUTLINE = 0xFF2C3A3C;
    private static final int WARN = 0xFFFF9A8F;

    /** One switch at a time, and it must outlive an activity recreation. */
    private static final ExecutorService EXEC = Executors.newSingleThreadExecutor();

    private final Handler ui = new Handler(Looper.getMainLooper());

    private TextView headline;
    private TextView detail;
    private TextView log;
    private Button toggleBtn;
    private Button refreshBtn;

    private boolean busy;
    private boolean isRear;
    private boolean known;
    private boolean recovering;
    private int recoverAttempts;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        setContentView(buildUi());
        doRefresh();

        String mode = getIntent() == null ? null : getIntent().getStringExtra("mode");
        if ("rear".equals(mode) || "main".equals(mode)) {
            switchTo(mode);
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        String mode = intent.getStringExtra("mode");
        if ("rear".equals(mode) || "main".equals(mode)) {
            switchTo(mode);
        }
    }

    /** The panel switch changes the density, so every dp has to be recomputed. */
    @Override
    public void onConfigurationChanged(Configuration config) {
        super.onConfigurationChanged(config);
        String kept = log == null ? "" : log.getText().toString();
        setContentView(buildUi());
        if (kept.length() > 0) log.setText(kept);
        if (busy) {
            toggleBtn.setEnabled(false);
            refreshBtn.setEnabled(false);
            headline.setText("正在切换…");
        }
        doRefresh();
    }

    // ---------------------------------------------------------------- ui

    private View buildUi() {
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(BG);
        root.setPadding(dp(20), dp(28), dp(20), dp(24));

        TextView title = new TextView(this);
        title.setText("双面屏");
        title.setTextSize(TypedValue.COMPLEX_UNIT_SP, 24);
        title.setTextColor(TEXT);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        root.addView(title);

        TextView sub = new TextView(this);
        sub.setText("Nubia X · 点一下换一块屏");
        sub.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        sub.setTextColor(MUTED);
        sub.setPadding(0, dp(4), 0, 0);
        root.addView(sub);

        // status card
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setBackground(round(CARD, 18));
        card.setPadding(dp(18), dp(16), dp(18), dp(16));
        LinearLayout.LayoutParams cardLp =
                new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT);
        cardLp.topMargin = dp(20);
        root.addView(card, cardLp);

        headline = new TextView(this);
        headline.setText("读取中…");
        headline.setTextSize(TypedValue.COMPLEX_UNIT_SP, 26);
        headline.setTextColor(TEXT);
        headline.setTypeface(Typeface.DEFAULT_BOLD);
        card.addView(headline);

        detail = new TextView(this);
        detail.setTextSize(TypedValue.COMPLEX_UNIT_SP, 13);
        detail.setTextColor(MUTED);
        detail.setPadding(0, dp(6), 0, 0);
        card.addView(detail);

        // primary action
        toggleBtn = new Button(this);
        toggleBtn.setAllCaps(false);
        toggleBtn.setText("切换屏幕");
        toggleBtn.setTextSize(TypedValue.COMPLEX_UNIT_SP, 17);
        toggleBtn.setTextColor(ACCENT_TEXT);
        toggleBtn.setTypeface(Typeface.DEFAULT_BOLD);
        toggleBtn.setBackground(round(ACCENT, 16));
        toggleBtn.setStateListAnimator(null);
        toggleBtn.setPadding(dp(8), dp(18), dp(8), dp(18));
        toggleBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                onToggle();
            }
        });
        LinearLayout.LayoutParams btnLp =
                new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT);
        btnLp.topMargin = dp(20);
        root.addView(toggleBtn, btnLp);

        refreshBtn = new Button(this);
        refreshBtn.setAllCaps(false);
        refreshBtn.setText("刷新状态");
        refreshBtn.setTextSize(TypedValue.COMPLEX_UNIT_SP, 14);
        refreshBtn.setTextColor(MUTED);
        refreshBtn.setBackground(roundOutline(0x00000000, OUTLINE, 14));
        refreshBtn.setStateListAnimator(null);
        refreshBtn.setPadding(dp(4), dp(12), dp(4), dp(12));
        refreshBtn.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                log.setText("");
                doRefresh();
            }
        });
        LinearLayout.LayoutParams refLp =
                new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT);
        refLp.topMargin = dp(10);
        root.addView(refreshBtn, refLp);

        TextView note = new TextView(this);
        note.setText("需要 root（Magisk）。首次点击会在弹窗里请求授权，之后不再打扰。"
                + "\n切到副屏用 720×1520 与 320dpi；切回主屏恢复 1080×2280 与 440dpi。"
                + "\n切换时屏幕会黑约 6 秒（DPI 重排藏在黑屏里），随后自动亮起，不会停黑。"
                + "\n想一步到位，桌面上的「副屏切换」快捷方式点一下就行。");
        note.setTextSize(TypedValue.COMPLEX_UNIT_SP, 11);
        note.setTextColor(MUTED);
        note.setLineSpacing(dp(3), 1f);
        LinearLayout.LayoutParams noteLp =
                new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.WRAP_CONTENT);
        noteLp.topMargin = dp(16);
        root.addView(note, noteLp);

        // output
        TextView logTitle = new TextView(this);
        logTitle.setText("输出");
        logTitle.setTextSize(TypedValue.COMPLEX_UNIT_SP, 11);
        logTitle.setTextColor(MUTED);
        logTitle.setPadding(dp(4), dp(18), 0, dp(6));
        root.addView(logTitle);

        LinearLayout logCard = new LinearLayout(this);
        logCard.setOrientation(LinearLayout.VERTICAL);
        logCard.setBackground(round(CARD, 14));
        logCard.setPadding(dp(14), dp(12), dp(14), dp(12));
        root.addView(logCard, new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));

        log = new TextView(this);
        log.setTextSize(TypedValue.COMPLEX_UNIT_SP, 11);
        log.setTextColor(MUTED);
        log.setTypeface(Typeface.MONOSPACE);
        log.setTextIsSelectable(true);
        log.setLineSpacing(dp(2), 1f);
        log.setText("—");
        logCard.addView(log);

        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(BG);
        scroll.setFillViewport(true);
        scroll.addView(root, new ScrollView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        return scroll;
    }

    private int dp(float value) {
        return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value,
                getResources().getDisplayMetrics()));
    }

    private GradientDrawable round(int color, float radiusDp) {
        GradientDrawable shape = new GradientDrawable();
        shape.setColor(color);
        shape.setCornerRadius(dp(radiusDp));
        return shape;
    }

    private GradientDrawable roundOutline(int color, int stroke, float radiusDp) {
        GradientDrawable shape = round(color, radiusDp);
        shape.setStroke(dp(1), stroke);
        return shape;
    }

    // ------------------------------------------------------------ actions

    private void onToggle() {
        if (busy) return;
        if (!known) {
            doRefresh();
            return;
        }
        switchTo(isRear ? "main" : "rear");
    }

    private void switchTo(final String mode) {
        if (busy) return;
        busy = true;
        final boolean toRear = "rear".equals(mode);

        headline.setText(toRear ? "正在切到副屏…" : "正在切回主屏…");
        headline.setTextColor(ACCENT);
        detail.setText("黑屏 → 调 DPI → 切面板 → 亮屏，约 6 秒，中途失败会自动退回");
        toggleBtn.setEnabled(false);
        refreshBtn.setEnabled(false);
        log.setText("");

        EXEC.execute(new Runnable() {
            @Override
            public void run() {
                String prep = pushHelper();
                final Result result = prep != null
                        ? new Result(-1, prep)
                        : su("sh " + HELPER + " " + mode);
                ui.post(new Runnable() {
                    @Override
                    public void run() {
                        busy = false;
                        toggleBtn.setEnabled(true);
                        refreshBtn.setEnabled(true);
                        headline.setTextColor(TEXT);
                        if (result.rc == 0) {
                            appendLog(result.out.trim());
                        } else {
                            appendLog("失败 rc=" + result.rc + "\n" + result.out.trim()
                                    + explain(result.out));
                        }
                        doRefresh();
                    }
                });
            }
        });
    }

    private void doRefresh() {
        EXEC.execute(new Runnable() {
            @Override
            public void run() {
                // The backlight is read along with the rest so a screen left
                // dark by an interrupted switch can be noticed and fixed here.
                final Result r = su("cat " + LCD + " 2>/dev/null; wm size; wm density; "
                        + "echo BL=$(cat " + BL + " 2>/dev/null)");
                ui.post(new Runnable() {
                    @Override
                    public void run() {
                        applyState(r.out);
                    }
                });
            }
        });
    }

    private void applyState(String out) {
        String lcd = null;
        String physSize = null, overSize = null, physDens = null, overDens = null;
        String backlight = null;

        String[] lines = out.split("\n");
        for (int i = 0; i < lines.length; i++) {
            String s = lines[i].trim();
            if (s.length() == 0) continue;
            if (s.startsWith("BL=")) {
                backlight = s.substring(3).trim();
            } else if (lcd == null && s.matches("\\d{1,3}")) {
                lcd = s;
            } else if (s.startsWith("Physical size:")) {
                physSize = s.substring("Physical size:".length()).trim();
            } else if (s.startsWith("Override size:")) {
                overSize = s.substring("Override size:".length()).trim();
            } else if (s.startsWith("Physical density:")) {
                physDens = s.substring("Physical density:".length()).trim();
            } else if (s.startsWith("Override density:")) {
                overDens = s.substring("Override density:".length()).trim();
            }
        }

        String size = overSize != null ? overSize : physSize;
        String dens = overDens != null ? overDens : physDens;

        boolean rear;
        if ("1".equals(lcd) || "3".equals(lcd)) {
            rear = true;
        } else if ("0".equals(lcd) || "2".equals(lcd)) {
            rear = false;
        } else {
            // no sysfs access: fall back to what the framework thinks
            rear = "720x1520".equals(size);
        }

        if (size == null) {
            headline.setText("未取得状态");
            headline.setTextColor(WARN);
            detail.setText("root 不可用？检查 Magisk 是否授权了本应用");
            toggleBtn.setText("重试");
            known = false;
            if (out.trim().length() > 0) appendLog(out.trim());
            return;
        }

        known = true;
        isRear = rear;
        headline.setText((rear ? "副屏  " : "主屏  ") + size);
        headline.setTextColor(TEXT);
        detail.setText("lcd_state=" + (lcd == null ? "?" : lcd)
                + " · 密度 " + (dens == null ? "?" : dens) + "dpi"
                + " · " + (rear ? "副屏 720×1520" : "主屏 1080×2280"));
        toggleBtn.setText(rear ? "切回主屏  1080×2280" : "切到副屏  720×1520");

        // A switch that was interrupted leaves the backlight at 0: the panel is
        // programmed but unlit, and nothing else in the system notices. Opening
        // this screen is then the way back, so fix it here - twice at most, in
        // case the helper cannot get root either.
        if (!busy && !recovering && recoverAttempts < 2 && "0".equals(backlight)) {
            recovering = true;
            recoverAttempts++;
            appendLog("检测到屏幕未点亮（背光 = 0），正在恢复…");
            EXEC.execute(new Runnable() {
                @Override
                public void run() {
                    final Result r = su("sh " + HELPER + " recover");
                    recovering = false;
                    ui.post(new Runnable() {
                        @Override
                        public void run() {
                            appendLog(r.out.trim());
                            doRefresh();
                        }
                    });
                }
            });
        }
    }

    private String explain(String out) {
        if (out == null) return "";
        String s = out.toLowerCase();
        if (s.contains("permission denied")) {
            return "\n需要 root：打开 Magisk → 超级用户，确认「双面屏」是允许状态。";
        }
        if (s.contains("not found") || s.contains("no such file")) {
            return "\n切换脚本没写进去，或副屏 HWC 模块没装。";
        }
        return "";
    }

    // -------------------------------------------------------------- root

    /** Writes the bundled helper to /data/local/tmp as root. */
    private String pushHelper() {
        String script;
        try {
            script = readAsset("nx_display.sh");
        } catch (IOException e) {
            return "读取内置脚本失败：" + e.getMessage();
        }

        StringBuilder body = new StringBuilder();
        body.append("cat > ").append(HELPER).append(" <<'NXEOF'\n");
        body.append(script);
        if (!script.endsWith("\n")) body.append('\n');
        body.append("NXEOF\n");
        body.append("chmod 0755 ").append(HELPER).append('\n');
        body.append("sync\n");
        body.append("exit\n");

        try {
            Process p = new ProcessBuilder("su").redirectErrorStream(true).start();
            OutputStream os = p.getOutputStream();
            os.write(body.toString().getBytes("UTF-8"));
            os.flush();
            os.close();
            String out = readAll(p.getInputStream());
            int rc = p.waitFor();
            if (rc != 0) return "写入 helper 失败 rc=" + rc + "：" + out.trim();
            return null;
        } catch (Exception e) {
            return "无法调用 su：" + e.getMessage();
        }
    }

    private Result su(String command) {
        try {
            Process p = new ProcessBuilder("su", "-c", command).redirectErrorStream(true).start();
            String out = readAll(p.getInputStream());
            int rc = p.waitFor();
            return new Result(rc, out);
        } catch (Exception e) {
            return new Result(-1, "无法调用 su：" + e.getMessage());
        }
    }

    private String readAsset(String name) throws IOException {
        InputStream in = getAssets().open(name);
        try {
            return readAll(in);
        } finally {
            try {
                in.close();
            } catch (IOException ignored) {
            }
        }
    }

    private static String readAll(InputStream in) throws IOException {
        BufferedReader reader = new BufferedReader(new InputStreamReader(in, "UTF-8"));
        StringBuilder sb = new StringBuilder();
        String line;
        while ((line = reader.readLine()) != null) {
            sb.append(line).append('\n');
        }
        return sb.toString();
    }

    private void appendLog(String text) {
        if (text == null || text.length() == 0) return;
        String current = log.getText().toString();
        if ("—".equals(current)) current = "";
        String merged = current.length() == 0 ? text : current + "\n" + text;
        if (merged.length() > 4000) {
            merged = merged.substring(merged.length() - 4000);
        }
        log.setText(merged);
    }

    private static final class Result {
        final int rc;
        final String out;

        Result(int rc, String out) {
            this.rc = rc;
            this.out = out == null ? "" : out;
        }
    }
}
