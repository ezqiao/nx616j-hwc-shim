package com.ezqiao.nx616j.panel;

import android.app.Activity;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.LinearLayout;
import android.widget.TextView;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.io.OutputStream;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * The home screen shortcut: one tap, the whole switch, no intermediate screen.
 *
 * It is deliberately almost empty. The interesting part of a switch happens with
 * the backlight at 0 - the user cannot see this activity for most of its life -
 * so anything drawn here is only the half second before the panel goes dark.
 *
 * The work still belongs to tools/nx_display.sh (shipped as an asset, run under
 * su). This class adds nothing but a target: `toggle` decides the direction from
 * the live panel state, so the shortcut never needs to know which panel is up.
 */
public class QuickSwitchActivity extends Activity {

    private static final String HELPER = "/data/local/tmp/nx616j_panel.sh";

    private static final int BG = 0xFF000000;
    private static final int TEXT = 0xFFF2F7F6;
    private static final int MUTED = 0xFF7E8C8A;
    private static final int WARN = 0xFFFF9A8F;

    /** A second tap must not queue a second switch behind the first one. */
    private static boolean RUNNING;

    /** Wall clock of the last start, so a killed run cannot wedge the flag. */
    private static long STARTED;

    /** Longest a switch can take: 6 s normal, plus the retry and rollback paths. */
    private static final long STALE_MS = 45000;

    private static final ExecutorService EXEC = Executors.newSingleThreadExecutor();

    private final Handler ui = new Handler(Looper.getMainLooper());

    private TextView title;
    private TextView sub;
    private boolean finished;

    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        setContentView(buildUi());

        if (RUNNING && System.currentTimeMillis() - STARTED < STALE_MS) {
            // onCreate again while a switch is in flight can only be a stray
            // launch; do not touch the panel from two places.
            title.setText("正在切换…");
            sub.setText("请稍候");
            return;
        }
        runSwitch();
    }

    private View buildUi() {
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(BG);
        root.setGravity(Gravity.CENTER);
        root.setPadding(dp(32), dp(32), dp(32), dp(48));

        // A soft dot so the dark screen does not look like a crash.
        View dot = new View(this);
        GradientDrawable shape = new GradientDrawable();
        shape.setShape(GradientDrawable.OVAL);
        shape.setColor(0xFF1F8F80);
        dot.setBackground(shape);
        LinearLayout.LayoutParams dotLp = new LinearLayout.LayoutParams(dp(10), dp(10));
        dotLp.bottomMargin = dp(22);
        root.addView(dot, dotLp);

        title = new TextView(this);
        title.setText("正在切换屏幕");
        title.setTextSize(TypedValue.COMPLEX_UNIT_SP, 22);
        title.setTextColor(TEXT);
        title.setTypeface(Typeface.DEFAULT_BOLD);
        title.setGravity(Gravity.CENTER);
        root.addView(title);

        sub = new TextView(this);
        sub.setText("黑屏 → 调 DPI → 切换面板 → 亮屏");
        sub.setTextSize(TypedValue.COMPLEX_UNIT_SP, 12);
        sub.setTextColor(MUTED);
        sub.setGravity(Gravity.CENTER);
        sub.setLineSpacing(dp(4), 1f);
        LinearLayout.LayoutParams subLp = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        subLp.topMargin = dp(10);
        root.addView(sub, subLp);

        root.setOnClickListener(new View.OnClickListener() {
            @Override
            public void onClick(View v) {
                if (!RUNNING && !finished) runSwitch();
            }
        });
        return root;
    }

    private int dp(float value) {
        return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, value,
                getResources().getDisplayMetrics()));
    }

    // ------------------------------------------------------------- the run

    private void runSwitch() {
        RUNNING = true;
        STARTED = System.currentTimeMillis();
        finished = false;
        title.setTextColor(TEXT);
        title.setText("正在切换屏幕");
        sub.setText("黑屏 → 调 DPI → 切换面板 → 亮屏");

        EXEC.execute(new Runnable() {
            @Override
            public void run() {
                String prep = pushHelper();
                final Result result = prep != null
                        ? new Result(-1, prep)
                        : su("sh " + HELPER + " toggle");
                ui.post(new Runnable() {
                    @Override
                    public void run() {
                        RUNNING = false;
                        if (result.rc == 0) {
                            finished = true;
                            // The panel is already the new one by now; the
                            // activity has nothing left to show.
                            finish();
                        } else {
                            showFailure(result);
                        }
                    }
                });
            }
        });
    }

    private void showFailure(Result result) {
        title.setTextColor(WARN);
        title.setText("切换失败");
        String hint = explain(result.out);
        sub.setText("已尝试退回原来的屏幕。\n" + hint + "\n\n点一下重试");
        sub.setTextColor(MUTED);
        sub.setTypeface(Typeface.MONOSPACE);
        sub.setTextSize(TypedValue.COMPLEX_UNIT_SP, 11);
        logFailure(result.out);
    }

    private static void logFailure(String out) {
        // A shortcut has no output box, so leave the reason in logcat.
        android.util.Log.e("nx616j-panel", out == null ? "(no output)" : out);
    }

    private String explain(String out) {
        if (out == null) return "没有输出。";
        String s = out.toLowerCase();
        if (s.contains("permission denied")) {
            return "需要 root：Magisk → 超级用户里把「双面屏」设为允许。";
        }
        if (s.contains("not found") || s.contains("no such file")) {
            return "切换脚本没写进去，或副屏 HWC 模块没装。";
        }
        if (s.contains("another switch")) {
            return "另一个切换还在进行中。";
        }
        return "详情见 logcat（tag: nx616j-panel）。";
    }

    // -------------------------------------------------------------- root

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

    private static final class Result {
        final int rc;
        final String out;

        Result(int rc, String out) {
            this.rc = rc;
            this.out = out == null ? "" : out;
        }
    }
}
