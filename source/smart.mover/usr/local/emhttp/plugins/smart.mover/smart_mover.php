#!/usr/bin/php
<?PHP
/*
 * Smart Mover - PHP Dispatcher
 * Handles AJAX status checks and start/stop commands from the web GUI.
 */

require_once("/usr/local/emhttp/plugins/dynamix/include/Wrappers.php");

$plugin = "smart.mover";
$daemon = "/usr/local/emhttp/plugins/{$plugin}/smart_mover";
$pidFile = "/var/run/smart_mover.pid";

// AJAX status check: GET ?check=1
if (!empty($_GET['check'])) {
    if (file_exists($pidFile)) {
        $pid = trim(file_get_contents($pidFile));
        echo (posix_kill((int)$pid, 0)) ? "1" : "0";
    } else {
        echo "0";
    }
    exit;
}

// AJAX cache percent: GET ?cache=1
if (!empty($_GET['cache'])) {
    $fstype = trim(shell_exec("findmnt -n -o FSTYPE /mnt/cache 2>/dev/null"));
    if ($fstype === "zfs") {
        $pct = trim(shell_exec("zfs list -Hpo available,used \$(findmnt -n -o SOURCE /mnt/cache) 2>/dev/null | awk '{printf \"%d\", (\$2 / (\$1 + \$2)) * 100}'"));
    } else {
        $pct = trim(shell_exec("df --output=pcent /mnt/cache 2>/dev/null | tail -n1 | tr -d '% '"));
    }
    echo $pct ?: "0";
    exit;
}

// AJAX stats: GET ?stats=1
if (!empty($_GET['stats'])) {
    $cfg = parse_plugin_cfg($plugin);
    $logFile = $cfg['logFile'] ?? '/tmp/smart_mover.log';
    $moved = 0;
    $failed = 0;
    $lastMove = "Never";
    if (file_exists($logFile)) {
        $moved = (int)trim(shell_exec("grep -c ' Moved:' " . escapeshellarg($logFile) . " 2>/dev/null"));
        $failed = (int)trim(shell_exec("grep -c ' FAILED:' " . escapeshellarg($logFile) . " 2>/dev/null"));
        $last = trim(shell_exec("grep ' Moved:' " . escapeshellarg($logFile) . " 2>/dev/null | tail -1 | cut -d' ' -f1-2"));
        if (!empty($last)) $lastMove = $last;
    }
    header('Content-Type: application/json');
    echo json_encode([
        'moved' => $moved,
        'failed' => $failed,
        'lastMove' => $lastMove,
    ]);
    exit;
}

// POST actions: start or stop
if ($_SERVER['REQUEST_METHOD'] === 'POST') {
    $action = $_POST['action'] ?? '';

    if ($action === 'start') {
        if (file_exists($pidFile)) {
            $pid = trim(file_get_contents($pidFile));
            if (posix_kill((int)$pid, 0)) {
                echo "already running";
                exit;
            }
        }
        shell_exec("nohup {$daemon} start > /dev/null 2>&1 &");
        echo "started";
    } elseif ($action === 'stop') {
        if (file_exists($pidFile)) {
            $pid = trim(file_get_contents($pidFile));
            posix_kill((int)$pid, SIGTERM);
            echo "stopping";
        } else {
            echo "not running";
        }
    } else {
        echo "unknown action";
    }
    exit;
}

echo "Smart Mover PHP dispatcher";
