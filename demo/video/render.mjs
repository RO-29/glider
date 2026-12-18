import { spawn } from "node:child_process";
import {
  access,
  mkdir,
  mkdtemp,
  readFile,
  rename,
  rm,
  stat,
  writeFile
} from "node:fs/promises";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, "../..");
const HTML = join(HERE, "storyboard.html");
const DOCS = join(ROOT, "docs");

const CHROME = process.env.CHROME_BIN ||
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";

const FFMPEG = process.env.FFMPEG_BIN || "ffmpeg";
const PREVIEWS = "/tmp/glider-demo-preview";
const SAVE_PREVIEWS = process.argv.includes("--save-previews");

const WIDTH = 1280;
const HEIGHT = 720;
const FPS = 30;
const FRAMES = 540;
const GIF_LIMIT = 3_500_000;

const KEYFRAMES = new Map([
  [60, "01-observe.png"],
  [135, "02-guide.png"],
  [285, "03-verified.png"],
  [330, "04-privacy.png"],
  [432, "05-confirmation.png"],
  [468, "06-denied.png"],
  [510, "07-summary.png"]
]);

const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

function timeout(promise, ms, label) {
  let timer;

  return Promise.race([
    promise,
    new Promise((_, reject) => {
      timer = setTimeout(() => {
        reject(new Error(`${label} exceeded ${ms} ms`));
      }, ms);
    })
  ]).finally(() => clearTimeout(timer));
}

function processDone(child, label) {
  return new Promise((resolve, reject) => {
    let errors = "";

    child.stderr?.on("data", chunk => {
      errors = (errors + chunk.toString()).slice(-6000);
    });

    child.once("error", reject);

    child.once("close", (code, signal) => {
      if (code === 0) {
        resolve();
      } else {
        reject(new Error(
          `${label} failed with ${signal || code}\n${errors.trim()}`
        ));
      }
    });
  });
}

async function runFFmpeg(args) {
  const child = spawn(FFMPEG, [
    "-hide_banner",
    "-loglevel", "error",
    "-nostdin",
    "-y",
    ...args
  ], {
    stdio: ["ignore", "ignore", "pipe"]
  });

  activeEncoder = child;

  try {
    await processDone(child, "ffmpeg");
  } finally {
    if (activeEncoder === child) activeEncoder = null;
  }
}

function launchChrome(profile) {
  const child = spawn(CHROME, [
    "--headless=new",
    "--disable-gpu",
    "--window-size=1280,720",
    "--force-device-scale-factor=1",
    "--remote-debugging-port=0",
    `--user-data-dir=${profile}`,
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-extensions",
    "--disable-background-networking",
    "--disable-component-update",
    "--disable-sync",
    "--disable-default-apps",
    "--disable-background-timer-throttling",
    "--disable-renderer-backgrounding",
    "--hide-scrollbars",
    "--force-color-profile=srgb",
    "about:blank"
  ], {
    stdio: ["ignore", "ignore", "pipe"]
  });

  let stderr = "";
  let launchError = null;

  child.on("error", error => {
    launchError = error;
  });

  child.stderr.on("data", chunk => {
    stderr = (stderr + chunk.toString()).slice(-16000);
  });

  async function endpoint() {
    const deadline = Date.now() + 20000;

    while (Date.now() < deadline) {
      if (launchError) throw launchError;

      if (child.exitCode !== null || child.signalCode !== null) {
        throw new Error(`Chrome exited during launch.\n${stderr}`);
      }

      const match = stderr.match(/DevTools listening on (ws:\/\/[^\s]+)/);

      if (match) return match[1];

      try {
        const content = await readFile(
          join(profile, "DevToolsActivePort"),
          "utf8"
        );

        const [port, path] = content.trim().split(/\r?\n/);

        if (/^\d+$/.test(port) && path?.startsWith("/devtools/")) {
          return `ws://127.0.0.1:${port}${path}`;
        }
      } catch (error) {
        if (error.code !== "ENOENT") throw error;
      }

      await delay(40);
    }

    throw new Error(`Chrome did not expose DevTools.\n${stderr}`);
  }

  return { child, endpoint };
}

class CDP {
  constructor(socket) {
    this.socket = socket;
    this.nextId = 1;
    this.pending = new Map();
    this.events = new Map();
    this.closed = false;

    socket.addEventListener("message", event => {
      const message = JSON.parse(event.data);

      if (message.id !== undefined) {
        const entry = this.pending.get(message.id);
        if (!entry) return;

        this.pending.delete(message.id);
        clearTimeout(entry.timer);

        if (message.error) {
          entry.reject(new Error(
            `${entry.method}: ${message.error.message}`
          ));
        } else {
          entry.resolve(message.result);
        }
        return;
      }

      const listeners = this.events.get(message.method);

      if (listeners) {
        for (const listener of [...listeners]) {
          listener(message.params || {});
        }
      }
    });

    socket.addEventListener("close", () => {
      this.closed = true;

      for (const entry of this.pending.values()) {
        clearTimeout(entry.timer);
        entry.reject(new Error(`CDP closed during ${entry.method}`));
      }

      this.pending.clear();
    });
  }

  static async connect(url) {
    const socket = new WebSocket(url);

    await timeout(new Promise((resolve, reject) => {
      socket.addEventListener("open", resolve, { once: true });
      socket.addEventListener("error", () => {
        reject(new Error(`Cannot connect to ${url}`));
      }, { once: true });
    }), 10000, "CDP connection");

    return new CDP(socket);
  }

  send(method, params = {}, timeoutMs = 20000) {
    if (this.closed || this.socket.readyState !== WebSocket.OPEN) {
      return Promise.reject(new Error("CDP socket is closed."));
    }

    const id = this.nextId++;

    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`CDP timeout in ${method}`));
      }, timeoutMs);

      this.pending.set(id, { resolve, reject, timer, method });

      try {
        this.socket.send(JSON.stringify({ id, method, params }));
      } catch (error) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(error);
      }
    });
  }

  once(method, timeoutMs = 15000) {
    return new Promise((resolve, reject) => {
      let listeners = this.events.get(method);

      if (!listeners) {
        listeners = new Set();
        this.events.set(method, listeners);
      }

      const listener = params => {
        clearTimeout(timer);
        listeners.delete(listener);
        resolve(params);
      };

      const timer = setTimeout(() => {
        listeners.delete(listener);
        reject(new Error(`Missing CDP event ${method}`));
      }, timeoutMs);

      listeners.add(listener);
    });
  }

  async evaluate(expression) {
    const response = await this.send("Runtime.evaluate", {
      expression,
      awaitPromise: false,
      returnByValue: true
    });

    if (response.exceptionDetails) {
      const details = response.exceptionDetails;
      throw new Error(
        details.exception?.description || details.text ||
        "Storyboard evaluation failed."
      );
    }

    return response.result.value;
  }

  close() {
    if (this.socket.readyState === WebSocket.OPEN) {
      this.socket.close();
    }
  }
}

async function pageTarget(browserURL) {
  const url = new URL(browserURL);
  const endpoint = `http://${url.host}/json/list`;
  const deadline = Date.now() + 10000;

  while (Date.now() < deadline) {
    const response = await fetch(endpoint, {
      signal: AbortSignal.timeout(3000)
    });

    if (!response.ok) {
      throw new Error(`DevTools target list returned ${response.status}`);
    }

    const targets = await response.json();
    const page = targets.find(target =>
      target.type === "page" && target.url === "about:blank"
    ) || targets.find(target => target.type === "page");

    if (page?.webSocketDebuggerUrl) {
      return page.webSocketDebuggerUrl;
    }

    await delay(50);
  }

  throw new Error("Chrome did not create a page target.");
}

async function initializePage(cdp) {
  await cdp.send("Page.enable");
  await cdp.send("Runtime.enable");

  await cdp.send("Emulation.setDeviceMetricsOverride", {
    width: WIDTH,
    height: HEIGHT,
    deviceScaleFactor: 1,
    mobile: false
  });

  const loaded = cdp.once("Page.loadEventFired");

  const [navigation] = await Promise.all([
    cdp.send("Page.navigate", {
      url: pathToFileURL(HTML).href
    }),
    loaded
  ]);

  if (navigation.errorText) {
    throw new Error(`Navigation failed: ${navigation.errorText}`);
  }

  const deadline = Date.now() + 10000;

  while (Date.now() < deadline) {
    const ready = await cdp.evaluate(`
      typeof window.renderFrame === "function" &&
      document.readyState === "complete" &&
      document.fonts.status === "loaded"
    `);

    if (ready) break;
    await delay(30);
  }

  const info = await cdp.evaluate(`({
    ready: typeof window.renderFrame === "function",
    fonts: document.fonts.status,
    frames: window.TOTAL_FRAMES,
    fps: window.FPS,
    width: innerWidth,
    height: innerHeight,
    scale: devicePixelRatio
  })`);

  if (!info.ready || info.fonts !== "loaded" ||
      info.frames !== FRAMES || info.fps !== FPS ||
      info.width !== WIDTH || info.height !== HEIGHT ||
      info.scale !== 1) {
    throw new Error(`Invalid storyboard state: ${JSON.stringify(info)}`);
  }
}

async function validateLayout(cdp) {
  const issues = await cdp.evaluate(`(() => {
    const problems = [];

    const selectors = [
      "#chapter", "#trace", "#trace-name", "#trace-args",
      "#task-input", "#add", "#reset", "#danger",
      "#credential-label", "#privacy-note", "#simulation",
      "#outcome", "#sandbox-status", "#token", "#mask",
      "#verified", "#pill", "#confirm", "#confirm-head",
      "#confirm-reason", "#guide1", "#guide2", "#shield-badge",
      "#tagline", "#shortcuts", "#shields", "#repo"
    ];

    const frames = [
      0, 60, 90, 135, 180, 205, 240, 258, 285,
      306, 330, 365, 390, 410, 432, 455, 470, 490, 539
    ];

    function visible(element) {
      for (let e = element; e; e = e.parentElement) {
        const s = getComputedStyle(e);
        if (s.display === "none" || s.visibility === "hidden" ||
            Number(s.opacity) === 0) return false;
      }
      return true;
    }

    for (const frame of frames) {
      window.renderFrame(frame);

      for (const selector of selectors) {
        const e = document.querySelector(selector);
        if (!e || !visible(e)) continue;

        const r = e.getBoundingClientRect();

        if (r.left < -1 || r.top < -1 ||
            r.right > 1281 || r.bottom > 721) {
          problems.push({ frame, selector, issue: "outside viewport" });
        }

        if (e.scrollWidth > e.clientWidth + 2 ||
            e.scrollHeight > e.clientHeight + 2) {
          problems.push({
            frame, selector, issue: "content overflow",
            content: [e.scrollWidth, e.scrollHeight],
            box: [e.clientWidth, e.clientHeight]
          });
        }
      }

      if (frame === 330) {
        const token = document.querySelector("#token");
        const mask = document.querySelector("#mask");

        if (getComputedStyle(token).visibility !== "hidden" ||
            getComputedStyle(mask).opacity !== "1") {
          problems.push({ frame, issue: "privacy mask is incomplete" });
        }
      }

      if (frame === 285 &&
          document.querySelector("#count").textContent !== "1") {
        problems.push({ frame, issue: "task creation failed" });
      }

      if (frame === 470 &&
          document.querySelector("#outcome").textContent !==
            "Outcome: Not triggered") {
        problems.push({ frame, issue: "unsafe outcome" });
      }
    }

    window.renderFrame(0);
    return problems;
  })()`);

  if (issues.length) {
    throw new Error(`Layout validation failed:\n${JSON.stringify(issues, null, 2)}`);
  }
}

function startVideoEncoder(output) {
  const child = spawn(FFMPEG, [
    "-hide_banner",
    "-loglevel", "error",
    "-y",
    "-f", "image2pipe",
    "-vcodec", "png",
    "-framerate", String(FPS),
    "-i", "pipe:0",
    "-an",
    "-frames:v", String(FRAMES),
    "-c:v", "libx264",
    "-pix_fmt", "yuv420p",
    "-crf", "20",
    "-preset", "medium",
    "-movflags", "+faststart",
    output
  ], {
    stdio: ["pipe", "ignore", "pipe"]
  });

  activeEncoder = child;

  let streamError = null;

  child.stdin.on("error", error => {
    streamError = error;
  });

  const done = processDone(child, "MP4 encoder");

  // Keep early encoder failures available while Chrome captures a frame.
  done.catch(() => {});

  async function write(buffer) {
    if (streamError) throw streamError;

    if (child.stdin.destroyed || !child.stdin.writable) {
      await done;
      throw new Error("MP4 encoder closed its input early.");
    }

    await Promise.race([
      new Promise((resolve, reject) => {
        child.stdin.write(buffer, error => {
          if (error) reject(error);
          else resolve();
        });
      }),
      done.then(() => {
        throw new Error("MP4 encoder stopped before the final frame.");
      })
    ]);
  }

  async function finish() {
    child.stdin.end();
    await done;
    if (activeEncoder === child) activeEncoder = null;
  }

  return { write, finish };
}

async function capture(cdp, output) {
  const encoder = startVideoEncoder(output);

  for (let frame = 0; frame < FRAMES; frame++) {
    if (interrupted) throw new Error("Render interrupted.");

    const evaluation = await cdp.send("Runtime.evaluate", {
      expression: `window.renderFrame(${frame})`,
      awaitPromise: false,
      returnByValue: true
    });

    if (evaluation.exceptionDetails) {
      throw new Error(
        `Frame ${frame}: ` +
        (evaluation.exceptionDetails.exception?.description ||
         evaluation.exceptionDetails.text)
      );
    }

    const screenshot = await cdp.send("Page.captureScreenshot", {
      format: "png",
      fromSurface: true,
      captureBeyondViewport: false
    }, 30000);

    const png = Buffer.from(screenshot.data, "base64");

    if (png.length < 24 ||
        png.readUInt32BE(0) !== 0x89504e47 ||
        png.readUInt32BE(16) !== WIDTH ||
        png.readUInt32BE(20) !== HEIGHT) {
      throw new Error(`Invalid screenshot at frame ${frame}.`);
    }

    await encoder.write(png);

    if (SAVE_PREVIEWS && KEYFRAMES.has(frame)) {
      await writeFile(join(PREVIEWS, KEYFRAMES.get(frame)), png);
    }

    if ((frame + 1) % FPS === 0) {
      process.stdout.write(
        `\rCaptured ${frame + 1}/${FRAMES} frames`
      );
    }
  }

  await encoder.finish();
  process.stdout.write("\n");
}

async function encodeGIF(mp4, gif, workDir) {
  const palette = join(workDir, "palette.png");
  const profiles = [
    { fps: 15, width: 960, colors: 256, dither: "none" },
    { fps: 12, width: 880, colors: 256, dither: "none" },
    { fps: 12, width: 800, colors: 192, dither: "none" },
    { fps: 10, width: 760, colors: 160, dither: "none" },
    { fps: 10, width: 720, colors: 128, dither: "none" }
  ];

  // Clean UI captures compress dramatically better without error-diffusion grain on smooth gradients.
  for (const p of profiles) {
    if (interrupted) throw new Error("Render interrupted.");
    const base = `fps=${p.fps},scale=${p.width}:-1:flags=lanczos`;

    await runFFmpeg([
      "-i", mp4,
      "-vf", `${base},palettegen=stats_mode=diff:max_colors=${p.colors}`,
      "-frames:v", "1",
      "-update", "1",
      palette
    ]);

    await runFFmpeg([
      "-i", mp4,
      "-i", palette,
      "-filter_complex",
      `[0:v]${base}[v];[v][1:v]paletteuse=dither=${p.dither}:diff_mode=rectangle`,
      "-an",
      "-loop", "0",
      "-gifflags", "+transdiff+offsetting",
      gif
    ]);

    const { size } = await stat(gif);

    console.log(
      `GIF ${p.width}w ${p.fps}fps ${p.colors} colors, ${(size / 1_000_000).toFixed(2)} MB`
    );

    if (size > 0 && size <= GIF_LIMIT) return size;
  }

  throw new Error(
    "GIF exceeds 3.5 MB at the minimum profile. " +
    "The previous published GIF was preserved."
  );
}

async function stopProcess(child) {
  if (!child || !child.pid ||
      child.exitCode !== null || child.signalCode !== null) return;

  const exited = new Promise(resolve => child.once("close", resolve));

  child.kill("SIGTERM");

  await Promise.race([exited, delay(1500)]);

  if (child.exitCode === null && child.signalCode === null) {
    child.kill("SIGKILL");
    await Promise.race([exited, delay(1500)]);
  }
}

let chrome = null;
let cdp = null;
let activeEncoder = null;
let interrupted = false;

function interrupt() {
  interrupted = true;
  cdp?.close();

  if (activeEncoder?.pid) activeEncoder.kill("SIGTERM");
  if (chrome?.pid) chrome.kill("SIGTERM");
}

process.once("SIGINT", interrupt);
process.once("SIGTERM", interrupt);

async function main() {
  if (Number(process.versions.node.split(".")[0]) < 22) {
    throw new Error("Node.js 22 or later is required.");
  }

  await access(HTML);
  await mkdir(DOCS, { recursive: true });

  if (SAVE_PREVIEWS) {
    await mkdir(PREVIEWS, { recursive: true });
  }

  const profile = await mkdtemp("/tmp/glider-chrome-");
  let workDir = null;

  try {
    workDir = await mkdtemp(join(DOCS, ".glider-render-"));

    const mp4 = join(workDir, "demo.mp4");
    const gif = join(workDir, "demo.gif");

    const browser = launchChrome(profile);
    chrome = browser.child;

    const browserURL = await browser.endpoint();
    const targetURL = await pageTarget(browserURL);

    cdp = await CDP.connect(targetURL);

    await initializePage(cdp);
    await validateLayout(cdp);

    console.log("Rendering 540 frames at 1280x720, 30 fps.");

    await capture(cdp, mp4);

    cdp.close();
    cdp = null;

    await stopProcess(chrome);
    chrome = null;

    const video = await stat(mp4);

    if (!video.isFile() || video.size < 1024) {
      throw new Error("The MP4 output is empty or incomplete.");
    }

    console.log(`MP4 ${(video.size / 1_000_000).toFixed(2)} MB`);

    await encodeGIF(mp4, gif, workDir);

    if (interrupted) throw new Error("Render interrupted.");

    await rename(mp4, join(DOCS, "demo.mp4"));
    await rename(gif, join(DOCS, "demo.gif"));

    console.log("Created docs/demo.mp4");
    console.log("Created docs/demo.gif");

    if (SAVE_PREVIEWS) {
      console.log(`Saved four previews in ${PREVIEWS}`);
    }
  } finally {
    cdp?.close();

    await Promise.allSettled([
      stopProcess(activeEncoder),
      stopProcess(chrome)
    ]);

    await rm(profile, {
      recursive: true,
      force: true,
      maxRetries: 5,
      retryDelay: 150
    });

    if (workDir) {
      await rm(workDir, {
        recursive: true,
        force: true,
        maxRetries: 5,
        retryDelay: 150
      });
    }
  }
}

main().catch(error => {
  console.error(error.stack || error.message);
  process.exitCode = interrupted ? 130 : 1;
});
