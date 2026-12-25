import http from "node:http";
import fs from "node:fs";
import { spawn } from "node:child_process";

const port = Number(process.env.COPIET_UPDATER_PORT || 8090);
const secret = (process.env.COPIET_UPDATER_SECRET || "").trim();
const statusFile = "/tmp/copiet-updater-status.json";
const updateScript = "/workspace/deploy/update.sh";
const versionPattern = /^(\d{4}\.\d{1,2}\.\d+(-dev)?|dev|release)$/;

let isUpdating = false;

function readStatus() {
    try {
        if (fs.existsSync(statusFile)) {
            return JSON.parse(fs.readFileSync(statusFile, "utf8"));
        }
    } catch {
        // Fallback to idle if file is unreadable
    }
    return {
        state: "Idle",
        message: "No update has been triggered.",
        updatedAt: Date.now()
    };
}

function writeStatus(payload) {
    fs.writeFileSync(statusFile, JSON.stringify({ ...payload, updatedAt: Date.now() }));
}

function sendJson(res, statusCode, body) {
    res.writeHead(statusCode, { "Content-Type": "application/json" });
    res.end(JSON.stringify(body));
}

const server = http.createServer((req, res) => {
    if (!secret || req.headers["x-updater-secret"] !== secret) {
        sendJson(res, 401, { error: "Unauthorized" });
        return;
    }

    if (req.method === "GET" && req.url === "/status") {
        sendJson(res, 200, readStatus());
        return;
    }

    if (req.method === "POST" && req.url === "/update") {
        if (isUpdating) {
            sendJson(res, 409, readStatus());
            return;
        }

        let rawBody = "";
        req.on("data", (chunk) => {
            rawBody += chunk;
            if (rawBody.length > 8192) req.destroy();
        });
        req.on("end", () => {
            let parsed;
            try {
                parsed = JSON.parse(rawBody || "{}");
            } catch {
                sendJson(res, 400, { error: "Malformed JSON body." });
                return;
            }

            const targetVersion = String(parsed.targetVersion || "").trim();
            if (!versionPattern.test(targetVersion)) {
                sendJson(res, 400, { error: "Invalid targetVersion." });
                return;
            }

            isUpdating = true;
            const initialStatus = {
                state: "BackingUp",
                targetVersion,
                message: `Starting update to ${targetVersion}...`,
                updatedAt: Date.now()
            };
            writeStatus(initialStatus);

            const args = [updateScript, targetVersion, "--status-file", statusFile];
            if (parsed.serverVersion && versionPattern.test(String(parsed.serverVersion).trim())) {
                args.push("--server-version", String(parsed.serverVersion).trim());
            }
            if (parsed.webVersion && versionPattern.test(String(parsed.webVersion).trim())) {
                args.push("--web-version", String(parsed.webVersion).trim());
            }
            if (parsed.whatsappVersion && versionPattern.test(String(parsed.whatsappVersion).trim())) {
                args.push("--whatsapp-version", String(parsed.whatsappVersion).trim());
            }
            if (parsed.autoRestoreDb === true) {
                args.push("--auto-restore-db");
            }

            const child = spawn("bash", args, {
                stdio: "inherit"
            });
            child.on("close", (code) => {
                isUpdating = false;
                const current = readStatus();
                if (code !== 0 && current.state !== "RolledBack" && current.state !== "Failed") {
                    writeStatus({
                        state: "Failed",
                        targetVersion,
                        message: `Update process exited with code ${code}.`
                    });
                }
            });

            sendJson(res, 202, initialStatus);
        });
        return;
    }

    sendJson(res, 404, { error: "Not found" });
});

server.listen(port, "0.0.0.0", () => {
    console.log(`[copiet-updater] Listening on :${port}`);
});
