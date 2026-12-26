import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";

const here = import.meta.dirname;
const day = 86400;
const now = 1793361600;

function refreshFixture() {
  const root = mkdtempSync(join(tmpdir(), "pigeon-refresh-"));
  const origin = join(root, "origin");
  const checkout = join(root, "checkout");
  const state = join(root, "state");
  const log = join(root, "log");
  const installed = join(state, "pigeon-refresh/installed");
  const git = (cwd: string, ...args: string[]) =>
    execFileSync("git", args, {
      cwd,
      encoding: "utf8",
      env: { ...process.env, GIT_AUTHOR_NAME: "t", GIT_AUTHOR_EMAIL: "t@t", GIT_COMMITTER_NAME: "t", GIT_COMMITTER_EMAIL: "t@t" },
    }).trim();

  const commit = (path: string, content: string) => {
    mkdirSync(dirname(join(origin, path)), { recursive: true });
    writeFileSync(join(origin, path), content);
    git(origin, "add", ".");
    git(origin, "commit", "-qm", path);
  };

  mkdirSync(origin);
  git(origin, "init", "-q", "-b", "main");
  mkdirSync(join(origin, "refresh"));
  copyFileSync(join(here, "pigeon-refresh"), join(origin, "refresh/pigeon-refresh"));
  commit("ios/App.swift", "app");
  git(root, "clone", "-q", origin, checkout);
  copyFileSync(join(here, "../ios/xtool.example.yml"), join(checkout, "ios/xtool.yml"));

  return {
    commit,
    branch: (name: string) => git(origin, "checkout", "-qb", name),
    forgetXtoolYml: () => rmSync(join(checkout, "ios/xtool.yml")),
    loseOrigin: () => rmSync(origin, { recursive: true }),
    originIosTree: () => git(origin, "rev-parse", "HEAD:ios"),
    run(phone: string, env: Record<string, string | undefined> = {}) {
      const before = existsSync(installed) ? statSync(installed).mtimeMs : undefined;
      const { status } = spawnSync(join(checkout, "refresh/pigeon-refresh"), {
        encoding: "utf8",
        env: {
          ...process.env,
          PATH: `${join(here, "stand-in")}:${process.env.PATH}`,
          XDG_STATE_HOME: state,
          USBMUXD_SOCKET_ADDRESS: "UNIX:/run/netmuxd.sock",
          STAND_IN_PHONE: phone,
          STAND_IN_LOG: log,
          STAND_IN_NOW: `${now}`,
          PIGEON_REFRESH_BRANCH: "main",
          ...env,
        },
      });
      if (existsSync(installed) && statSync(installed).mtimeMs !== before) utimesSync(installed, now, now);
      return status;
    },
    installedDaysAgo(days: number) {
      const at = now - days * day;
      utimesSync(installed, at, at);
    },
    recorded: () => readFileSync(installed, "utf8").trim(),
    log: () => (existsSync(log) ? readFileSync(log, "utf8").trim().split("\n") : []),
  };
}

test("installs over Wi-Fi on the first run and records the ios tree it installed", () => {
  const refresh = refreshFixture();
  assert.equal(refresh.run("wifi"), 0);
  assert.deepEqual(refresh.log(), [`install ${refresh.originIosTree()} wifi`]);
  assert.equal(refresh.recorded(), refresh.originIosTree());
});

test("leaves a fresh install alone", () => {
  const refresh = refreshFixture();
  refresh.run("wifi");
  refresh.installedDaysAgo(2);
  assert.equal(refresh.run("wifi"), 0);
  assert.equal(refresh.log().length, 1);
});

test("reinstalls after main changes ios/", () => {
  const refresh = refreshFixture();
  refresh.run("wifi");
  refresh.commit("ios/App.swift", "app 2");
  assert.equal(refresh.run("wifi"), 0);
  assert.deepEqual(refresh.log().at(-1), `install ${refresh.originIosTree()} wifi`);
  assert.equal(refresh.log().length, 2);
});

test("leaves the install alone when main changes nothing in ios/", () => {
  const refresh = refreshFixture();
  refresh.run("wifi");
  refresh.commit("core/main.rs", "daemon");
  assert.equal(refresh.run("wifi"), 0);
  assert.equal(refresh.log().length, 1);
});

test("reinstalls an install three days old though ios/ is unchanged", () => {
  const refresh = refreshFixture();
  refresh.run("wifi");
  refresh.installedDaysAgo(3);
  assert.equal(refresh.run("wifi"), 0);
  assert.equal(refresh.log().length, 2);
});

test("installs over the cable when the phone is not on the Wi-Fi", () => {
  const refresh = refreshFixture();
  assert.equal(refresh.run("cable"), 0);
  assert.deepEqual(refresh.log(), [`install ${refresh.originIosTree()} cable`]);
});

test("prefers the Wi-Fi when the phone is also on the cable", () => {
  const refresh = refreshFixture();
  refresh.run("wifi cable");
  assert.deepEqual(refresh.log(), [`install ${refresh.originIosTree()} wifi`]);
});

test("follows the branch PIGEON_REFRESH_BRANCH names", () => {
  const refresh = refreshFixture();
  refresh.run("wifi");
  refresh.branch("release");
  refresh.commit("ios/App.swift", "release");
  assert.equal(refresh.run("wifi", { PIGEON_REFRESH_BRANCH: "release" }), 0);
  assert.deepEqual(refresh.log().at(-1), `install ${refresh.originIosTree()} wifi`);
});

test("pulls nothing without a branch to follow and keeps what is checked out", () => {
  const refresh = refreshFixture();
  refresh.run("wifi", { PIGEON_REFRESH_BRANCH: undefined });
  const tree = refresh.recorded();
  refresh.commit("ios/App.swift", "app 2");
  refresh.installedDaysAgo(3);
  assert.equal(refresh.run("wifi", { PIGEON_REFRESH_BRANCH: undefined }), 0);
  assert.deepEqual(refresh.log(), [`install ${tree} wifi`, `install ${tree} wifi`]);
});

test("installs nothing without ios/xtool.yml", () => {
  const refresh = refreshFixture();
  refresh.forgetXtoolYml();
  assert.equal(refresh.run("wifi"), 1);
  assert.deepEqual(refresh.log(), []);
});

test("installs what is checked out when the branch cannot be pulled", () => {
  const refresh = refreshFixture();
  const tree = refresh.originIosTree();
  refresh.loseOrigin();
  assert.equal(refresh.run("wifi"), 0);
  assert.deepEqual(refresh.log(), [`install ${tree} wifi`]);
});

test("fails without a warning before anything was ever installed", () => {
  const refresh = refreshFixture();
  assert.equal(refresh.run(""), 1);
  assert.deepEqual(refresh.log(), []);
});

test("fails without a warning while three or more days are left", () => {
  const refresh = refreshFixture();
  refresh.run("wifi");
  refresh.installedDaysAgo(3.5);
  assert.equal(refresh.run(""), 1);
  assert.equal(refresh.log().length, 1);
});

test("warns as soon as fewer than three days are left", () => {
  const refresh = refreshFixture();
  refresh.run("wifi");
  refresh.installedDaysAgo(4.5);
  assert.equal(refresh.run(""), 1);
  assert.match(refresh.log().at(-1)!, /Days left before it stops launching: 3\./);
});

test("warns once per day left when fewer than three days are left and the phone is away", () => {
  const refresh = refreshFixture();
  refresh.run("wifi");
  refresh.installedDaysAgo(5);
  assert.equal(refresh.run(""), 1);
  assert.equal(refresh.run(""), 1);
  refresh.installedDaysAgo(6);
  assert.equal(refresh.run(""), 1);
  assert.deepEqual(
    refresh.log().slice(1).map((line) => line.match(/^notify -u critical Pigeon could not be reinstalled on the iPhone Days left before it stops launching: (\d+)\./)?.[1]),
    ["2", "1"],
  );
});

test("warns when the install itself fails with fewer than three days left, and keeps the old record", () => {
  const refresh = refreshFixture();
  refresh.run("wifi");
  const before = refresh.recorded();
  refresh.commit("ios/App.swift", "broken");
  refresh.installedDaysAgo(5);
  assert.equal(refresh.run("wifi", { STAND_IN_INSTALL_EXIT: "1" }), 1);
  assert.match(refresh.log().at(-1)!, /^notify -u critical Pigeon could not be reinstalled on the iPhone Days left before it stops launching: 2\. .*or the build failed/);
  assert.equal(refresh.recorded(), before);
});

test("warns again after a successful install has reset the count", () => {
  const refresh = refreshFixture();
  refresh.run("wifi");
  refresh.installedDaysAgo(5);
  refresh.run("");
  refresh.installedDaysAgo(3);
  refresh.run("wifi");
  refresh.installedDaysAgo(5);
  refresh.run("");
  assert.equal(refresh.log().filter((line) => line.startsWith("notify")).length, 2);
});
