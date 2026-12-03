<?php
declare(strict_types=1);
/**
 * Tab Container: Service Manager
 * Provides comprehensive service inspection and lifecycle management.
 * Explicitly structures and distinguishes services that belong to us (WTC Platform & Web Stack)
 * from system services running on the Linux kernel and operating system.
 */

/*
 * Lazy-load shell: the full tab needs a backend `--json services` call plus per-unit
 * dpkg/apt/CVE audits, which can take several seconds on a Pi. Render an instant skeleton
 * first and pull the heavy content in with `full=1` so the tab switch feels immediate.
 */
if (($_GET['full'] ?? '') !== '1') {
    $lazyQs = $_GET;
    unset($lazyQs['spa']);
    $lazyQs['p'] = 'services';
    $lazyQs['spa'] = '1';
    $lazyQs['full'] = '1';
    $lazyUrl = '/?' . http_build_query($lazyQs);
    ?>
<div id="servicesLazyRoot" data-src="<?= htmlspecialchars($lazyUrl, ENT_QUOTES) ?>">
    <style>
        #servicesLazyRoot .svc-skel { background: linear-gradient(90deg,#161b22 0%,#21262d 50%,#161b22 100%); background-size: 200% 100%; animation: svcSkel 1.2s ease-in-out infinite; border-radius: 6px; }
        @keyframes svcSkel { 0% { background-position: 200% 0 } 100% { background-position: -200% 0 } }
    </style>
    <div class="card" style="margin-bottom:14px">
        <div style="display:flex;align-items:center;gap:10px;margin-bottom:12px">
            <h2 style="margin:0">⚙️ Service Manager</h2>
            <span id="servicesLazyStatus" class="pill" style="background:#0d2a4a;color:#79c0ff">⏳ Loading services &amp; security audit…</span>
        </div>
        <div style="display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:10px">
            <div class="svc-skel" style="height:64px"></div>
            <div class="svc-skel" style="height:64px"></div>
            <div class="svc-skel" style="height:64px"></div>
            <div class="svc-skel" style="height:64px"></div>
        </div>
    </div>
    <div class="card">
        <div class="svc-skel" style="height:22px;width:240px;margin-bottom:12px"></div>
        <?php for ($i = 0; $i < 8; $i++): ?>
            <div class="svc-skel" style="height:34px;margin-bottom:8px"></div>
        <?php endfor; ?>
    </div>
</div>
<script>
(function () {
    var root = document.getElementById('servicesLazyRoot');
    if (!root) return;
    var src = root.getAttribute('data-src');
    function runScripts(container) {
        container.querySelectorAll('script').forEach(function (old) {
            var s = document.createElement('script');
            Array.from(old.attributes).forEach(function (a) { s.setAttribute(a.name, a.value); });
            s.textContent = old.src ? old.textContent : old.textContent.replace(/^(let|const)\s+/gm, 'var ');
            old.parentNode.replaceChild(s, old);
        });
    }
    function load(attempt) {
        fetch(src, { headers: { 'X-Requested-With': 'SPA', 'Accept': 'text/html' }, credentials: 'same-origin' })
            .then(function (res) { if (!res.ok) throw new Error('HTTP ' + res.status); return res.text(); })
            .then(function (html) {
                // User navigated away while we were loading: drop the result
                if (!document.body.contains(root)) return;
                var wrap = document.createElement('div');
                wrap.id = 'servicesLazyContent';
                wrap.innerHTML = html;
                root.parentNode.replaceChild(wrap, root);
                runScripts(wrap);
                document.dispatchEvent(new CustomEvent('wtc:services-loaded'));
            })
            .catch(function (err) {
                if (!document.body.contains(root)) return;
                if (attempt < 1) { setTimeout(function () { load(attempt + 1); }, 800); return; }
                var st = document.getElementById('servicesLazyStatus');
                if (st) {
                    st.style.background = '#3c181a'; st.style.color = '#ff7b72';
                    st.innerHTML = '⚠️ Failed to load services (' + String(err.message || err).replace(/[<>&]/g, '') + ') – <a href="#" style="color:#79c0ff">retry</a>';
                    var a = st.querySelector('a');
                    if (a) a.onclick = function (e) { e.preventDefault(); st.style.background = '#0d2a4a'; st.style.color = '#79c0ff'; st.textContent = '⏳ Retrying…'; load(0); };
                }
            });
    }
    load(0);
})();
</script>
    <?php
    return;
}

$svcData = wj('services');

if (!is_array($svcData)) {
    $svcData = [];
}

$summary = $svcData['summary'] ?? [
    'total' => 0,
    'running' => 0,
    'stopped' => 0,
    'failed' => 0,
    'ours_count' => 0,
    'system_count' => 0
];

$ourServices = $svcData['ours'] ?? [];
$systemServices = $svcData['system'] ?? [];

$secReport = $svcData['security'] ?? null;
if (!is_array($secReport) || empty($secReport)) {
    // No live scan data available: show an empty report rather than invented findings
    $secReport = [
        'grade' => '?',
        'grade_label' => 'Not scanned - press Scan Vulnerabilities',
        'grade_color' => '#8b949e',
        'total_vulnerabilities' => 0,
        'critical_count' => 0,
        'high_count' => 0,
        'medium_count' => 0,
        'low_count' => 0,
        'issues' => [],
        'services' => [],
        'timestamp' => date('c')
    ];
}

$serviceSecurityMap = [];
if (!empty($secReport['services']) && is_array($secReport['services'])) {
    foreach ($secReport['services'] as $svcSec) {
        if (!empty($svcSec['unit'])) {
            $serviceSecurityMap[$svcSec['unit']] = $svcSec;
            $bare = preg_replace('/\.service$/', '', $svcSec['unit']);
            $serviceSecurityMap[$bare] = $svcSec;
        }
    }
}

if (!function_exists('wtc_js_json')) {
    function wtc_js_json($data, string $fallback = 'null'): string {
        $flags = JSON_HEX_TAG | JSON_HEX_APOS | JSON_HEX_QUOT | JSON_HEX_AMP
            | JSON_INVALID_UTF8_SUBSTITUTE | JSON_PARTIAL_OUTPUT_ON_ERROR;
        $out = json_encode($data, $flags);
        return ($out === false || $out === '') ? $fallback : $out;
    }
}

require_once __DIR__ . '/../cve_client.php';

// Known CVE and vulnerability mitigation catalog across all managed services
$knownServiceAdvisories = get_cve_threat_catalog();

// Check if MariaDB port 3306 is currently exposed to LAN
$isDbPortExposed = false;
foreach ($secReport['issues'] ?? [] as $iss) {
    if (($iss['id'] ?? '') === 'db_port_exposed') {
        $isDbPortExposed = true;
        break;
    }
}
if ($isDbPortExposed && isset($knownServiceAdvisories['mariadb'])) {
    foreach ($knownServiceAdvisories['mariadb'] as &$adv) {
        if (($adv['id'] ?? '') === 'SEC-BIND-01') {
            $adv['status'] = 'pending';
            $adv['severity'] = 'high';
            $adv['title'] = 'MariaDB Port 3306 Exposed to LAN (0.0.0.0 / :: Interface)';
            $adv['desc'] = 'MariaDB is listening on public interfaces instead of binding strictly to loopback (127.0.0.1).';
            $adv['mitigation'] = 'Apply 1-click patch to bind MariaDB strictly to 127.0.0.1 in 99-wtc-bind.cnf.';
        }
    }
    unset($adv);
}

// Separate our services into WTC platform core vs web application stack daemons
$wtcPlatform = [];
$webStack = [];
foreach ($ourServices as $s) {
    if (($s['type'] ?? '') === 'platform' || str_starts_with((string)$s['unit'], 'wtc-')) {
        $wtcPlatform[] = $s;
    } else {
        $webStack[] = $s;
    }
}

function get_service_version(string $unit, array $serviceSecurityMap): array {
    $sec = $serviceSecurityMap[$unit] ?? $serviceSecurityMap[$unit . '.service'] ?? null;
    $installed = function_exists('resolve_service_version') ? resolve_service_version($unit) : '';
    if ($installed === '' || $installed === 'installed') {
        $installed = (string)($sec['installed_version'] ?? '');
    }
    $candidate = (string)($sec['candidate_version'] ?? '');
    $hasPatch = !empty($sec['has_patch']);

    if (empty($installed) || $installed === 'installed') {
        $u = strtolower($unit);
        if (str_starts_with($u, 'php')) {
            $installed = (defined('PHP_VERSION') && PHP_VERSION ? PHP_VERSION : '');
        } elseif (str_starts_with($u, 'wtc-')) {
            $installed = '1.2.0 (PiLab)';
        } else {
            $installed = '';
        }
    }

    $verNoEpoch = preg_replace('/^[0-9]+:/', '', $installed);
    $short = $verNoEpoch;
    if (preg_match('/^([0-9]+\.[0-9]+(?:\.[0-9]+)?)/', $verNoEpoch, $m)) {
        $short = $m[1];
    } elseif (preg_match('/^([0-9]+(?:\.[0-9]+)?p[0-9]+)/i', $verNoEpoch, $m)) {
        $short = $m[1];
    }

    return [
        'full' => $installed,
        'short' => $short,
        'candidate' => $candidate,
        'has_patch' => $hasPatch
    ];
}

// Precalculate CVE threat intelligence audits across all services
$serviceAuditsMap = [];
$allServicesList = array_merge($ourServices, $systemServices);
foreach ($allServicesList as $srv) {
    $uName = (string)($srv['unit'] ?? '');
    if ($uName !== '') {
        $vInfo = get_service_version($uName, $serviceSecurityMap);
        $audits = audit_service_cves($uName, $vInfo['full'], $secReport['issues'] ?? []);
        $serviceAuditsMap[$uName] = $audits;
        $bare = preg_replace('/\.service$/', '', $uName);
        $serviceAuditsMap[$bare] = $audits;
    }
}

// Synchronize all detected service CVEs directly into the top scanner report
if (!isset($secReport['issues']) || !is_array($secReport['issues'])) {
    $secReport['issues'] = [];
}
$existingIssueIds = array_column($secReport['issues'], 'id');
$existingRemIds = array_column($secReport['issues'], 'remediation_id');

foreach ($allServicesList as $srv) {
    $uName = (string)($srv['unit'] ?? '');
    if ($uName === '') continue;
    $bare = preg_replace('/\.service$/', '', $uName);
    $audits = $serviceAuditsMap[$uName] ?? $serviceAuditsMap[$bare] ?? [];
    $pending = array_values(array_filter($audits, fn($c) => ($c['status'] ?? '') === 'pending' || !empty($c['is_affected'])));

    foreach ($pending as $cve) {
        if (($cve['id'] ?? '') === 'SEC-BIND-01') continue;

        $issueId = 'patch_' . $uName;
        $remedId = 'patch_' . $uName;

        if (!in_array($issueId, $existingIssueIds, true) && !in_array($remedId, $existingRemIds, true)) {
            $vInfo = get_service_version($uName, $serviceSecurityMap);
            $cveId = (string)($cve['id'] ?? 'CVE');
            $sev = strtolower((string)($cve['severity'] ?? 'high'));
            $cveTitle = (string)($cve['title'] ?? 'Security Advisory');
            $fixedTarget = (string)($cve['fixed_version'] ?? 'latest update');

            $secReport['issues'][] = [
                'id' => $issueId,
                'category' => 'package_cve',
                'severity' => $sev,
                'title' => $cveId . ' in ' . $uName . ': ' . $cveTitle,
                'desc' => 'Installed version (' . $vInfo['full'] . ') is affected by ' . $cveId . '. Fixed in ' . $fixedTarget . '.',
                'remediation' => 'Apply 1-click patch for ' . $uName . ' in the Services Monitor.',
                'can_remediate' => true,
                'remediation_id' => $remedId,
                'unit' => $uName,
                'cve_id' => $cveId
            ];
            $existingIssueIds[] = $issueId;
            $existingRemIds[] = $remedId;

            if (!isset($serviceSecurityMap[$uName])) {
                $serviceSecurityMap[$uName] = [
                    'unit' => $uName,
                    'has_patch' => true,
                    'installed_version' => $vInfo['full'],
                    'candidate_version' => $fixedTarget,
                    'cve' => $cveId
                ];
                $serviceSecurityMap[$bare] = $serviceSecurityMap[$uName];
            } else {
                $serviceSecurityMap[$uName]['has_patch'] = true;
                $serviceSecurityMap[$uName]['cve'] = $cveId;
                if (empty($serviceSecurityMap[$uName]['candidate_version']) && $fixedTarget !== '') {
                    $serviceSecurityMap[$uName]['candidate_version'] = $fixedTarget;
                }
                $serviceSecurityMap[$bare] = $serviceSecurityMap[$uName];
            }
        }
    }
}

// Recalculate summary metrics and grade based on the complete synchronized issues
$secReport['total_vulnerabilities'] = count($secReport['issues']);
$secReport['critical_count'] = count(array_filter($secReport['issues'], fn($i) => strtolower((string)($i['severity'] ?? '')) === 'critical'));
$secReport['high_count'] = count(array_filter($secReport['issues'], fn($i) => strtolower((string)($i['severity'] ?? '')) === 'high'));
$secReport['medium_count'] = count(array_filter($secReport['issues'], fn($i) => strtolower((string)($i['severity'] ?? '')) === 'medium'));
$secReport['low_count'] = count(array_filter($secReport['issues'], fn($i) => strtolower((string)($i['severity'] ?? '')) === 'low'));

if ($secReport['critical_count'] > 0 || $secReport['total_vulnerabilities'] >= 100 || $secReport['high_count'] >= 25) {
    $secReport['grade'] = 'F';
    $secReport['grade_label'] = 'Critical Risk';
    $secReport['grade_color'] = '#f85149';
} elseif ($secReport['high_count'] >= 5 || $secReport['total_vulnerabilities'] >= 25) {
    $secReport['grade'] = 'D';
    $secReport['grade_label'] = 'High Risk';
    $secReport['grade_color'] = '#ff7b72';
} elseif ($secReport['high_count'] > 0 || $secReport['medium_count'] >= 10) {
    $secReport['grade'] = 'C';
    $secReport['grade_label'] = 'Needs Attention';
    $secReport['grade_color'] = '#db6d28';
} elseif ($secReport['medium_count'] > 0 || $secReport['low_count'] >= 5) {
    $secReport['grade'] = 'B';
    $secReport['grade_label'] = 'Fair';
    $secReport['grade_color'] = '#d29922';
} elseif ($secReport['low_count'] > 0) {
    $secReport['grade'] = 'A';
    $secReport['grade_label'] = 'Good';
    $secReport['grade_color'] = '#58a6ff';
} else {
    $secReport['grade'] = 'A+';
    $secReport['grade_label'] = 'Excellent';
    $secReport['grade_color'] = '#3fb950';
}

// Calculate total monitored services and how many are currently patched & hardened
$patchedServicesCount = 0;
$totalMonitoredUnits = count($allServicesList);
foreach ($allServicesList as $srv) {
    $uName = (string)($srv['unit'] ?? '');
    if ($uName === '') continue;
    $bare = preg_replace('/\.service$/', '', $uName);
    $audits = $serviceAuditsMap[$uName] ?? $serviceAuditsMap[$bare] ?? [];
    $pending = array_values(array_filter($audits, fn($c) => ($c['status'] ?? '') === 'pending' || !empty($c['is_affected'])));
    $sec = $serviceSecurityMap[$uName] ?? $serviceSecurityMap[$bare] ?? null;
    $hasPatch = !empty($sec['has_patch']);
    $isDbExposed = (str_starts_with(strtolower($uName), 'mariadb') || str_starts_with(strtolower($uName), 'mysql')) && !empty($isDbPortExposed);
    if (empty($pending) && !$hasPatch && !$isDbExposed) {
        $patchedServicesCount++;
    }
}

function service_version_badge(string $unit, array $serviceSecurityMap): string {
    global $serviceAuditsMap;
    $v = get_service_version($unit, $serviceSecurityMap);
    $verText = 'v' . $v['short'];
    if (str_starts_with($unit, 'wtc-')) {
        $verText = 'v1.2.0';
    }

    $audits = $serviceAuditsMap[$unit] ?? $serviceAuditsMap[preg_replace('/\.service$/', '', $unit)] ?? [];
    $pendingCves = array_values(array_filter($audits, fn($c) => ($c['status'] ?? '') === 'pending' || !empty($c['is_affected'])));

    if (!empty($pendingCves)) {
        $primary = $pendingCves[0];
        $targetVer = !empty($primary['fixed_version']) ? $primary['fixed_version'] : (!empty($v['candidate']) ? $v['candidate'] : 'Update');
        if (preg_match('/([0-9]+\.[0-9]+(?:\.[0-9]+)?(?:\+)?)/', $targetVer, $m)) {
            $targetVer = $m[1];
        }
        return '<span id="ver-badge-' . h($unit) . '" class="pill service-ver-badge" style="font-size:0.72rem;background:#3c181a;color:#ff7b72;border:1px solid #da363366;padding:1px 6px;cursor:pointer" onclick="openServicePatchModal(\'' . h($unit) . '\')" title="Installed: ' . h($v['full']) . ' &bull; Target Patch: ' . h($primary['fixed_version'] ?? $targetVer) . ' &bull; Vulnerable to ' . h($primary['id'] ?? '') . '">' . h($verText) . ' ➔ ' . h($targetVer) . '</span>';
    }

    if ($v['has_patch'] && !empty($v['candidate'])) {
        return '<span id="ver-badge-' . h($unit) . '" class="pill service-ver-badge" style="font-size:0.72rem;background:#3c181a;color:#ff7b72;border:1px solid #da363366;padding:1px 6px;cursor:pointer" onclick="openServicePatchModal(\'' . h($unit) . '\')" title="Installed: ' . h($v['full']) . ' &bull; Update Available: ' . h($v['candidate']) . '">' . h($verText) . ' ➔ ' . h($v['candidate']) . '</span>';
    }

    return '<span id="ver-badge-' . h($unit) . '" class="pill service-ver-badge" style="font-size:0.72rem;background:#161b22;color:#79c0ff;border:1px solid #30363d;padding:1px 6px" title="Installed package version: ' . h($v['full']) . '">' . h($verText) . '</span>';
}

function get_service_advisories(string $unit, array $knownServiceAdvisories, ?array $sec): array {
    global $serviceAuditsMap;
    $bare = preg_replace('/\.service$/', '', $unit);
    if (!empty($serviceAuditsMap[$unit])) {
        return $serviceAuditsMap[$unit];
    }
    if (!empty($serviceAuditsMap[$bare])) {
        return $serviceAuditsMap[$bare];
    }
    return $knownServiceAdvisories[$bare] ?? [];
}

function service_status_badge(array $s): string {
    $act = strtolower((string)($s['active'] ?? 'inactive'));
    $sub = strtolower((string)($s['sub'] ?? ''));
    if (!empty($s['is_failed']) || $act === 'failed') {
        return '<span class="pill off" style="background:#da3633;color:#fff">failed</span>';
    }
    if ($act === 'active') {
        if ($sub === 'running' || $sub === 'listening') {
            return '<span class="pill ok">active (' . h($sub) . ')</span>';
        }
        if ($sub === 'exited' || $sub === 'waiting') {
            return '<span class="pill ok" style="background:#1f6feb;color:#fff">active (' . h($sub) . ')</span>';
        }
        return '<span class="pill ok">active</span>';
    }
    return '<span class="pill off">stopped</span>';
}

function service_boot_badge(array $s): string {
    $en = strtolower((string)($s['enabled'] ?? 'disabled'));
    if ($en === 'enabled') {
        return '<span class="pill ok" style="background:#1b4728;color:#56d364;font-size:0.75rem;padding:2px 8px">boot: on</span>';
    }
    if ($en === 'static') {
        return '<span class="pill off" style="background:#21262d;color:#8b949e;font-size:0.75rem;padding:2px 8px">boot: static</span>';
    }
    return '<span class="pill off" style="background:#30363d;color:#c9d1d9;font-size:0.75rem;padding:2px 8px">boot: off</span>';
}

function service_security_badge(string $unit, array $serviceSecurityMap, array $secIssues = []): string {
    global $serviceAuditsMap;
    $sec = $serviceSecurityMap[$unit] ?? $serviceSecurityMap[$unit . '.service'] ?? null;
    $v = get_service_version($unit, $serviceSecurityMap);
    $audits = $serviceAuditsMap[$unit] ?? $serviceAuditsMap[preg_replace('/\.service$/', '', $unit)] ?? audit_service_cves($unit, $v['full'], $secIssues);

    $pendingCves = array_values(array_filter($audits, fn($c) => ($c['status'] ?? '') === 'pending' || !empty($c['is_affected'])));

    if (!empty($pendingCves)) {
        // Find most critical pending CVE
        $primary = $pendingCves[0];
        foreach ($pendingCves as $c) {
            if (($c['cvss'] ?? 0) > ($primary['cvss'] ?? 0)) {
                $primary = $c;
            }
        }

        if (($primary['id'] ?? '') === 'SEC-BIND-01') {
            return '<span class="pill sec-badge-interactive" style="background:#3c181a;color:#f85149;border:1px solid #da3633;font-size:0.75rem;padding:2px 8px;cursor:pointer" '
                . 'onclick="openServicePatchModal(\'' . h($unit) . '\')" '
                . 'onmouseenter="showSecTooltip(this, \'' . h($unit) . '\', \'' . h($v['full']) . '\', true)" '
                . 'onmouseleave="hideSecTooltip()">'
                . '⚠️ LAN Exposed (3306)'
                . '</span>';
        }

        $tag = h($primary['id'] ?? 'Vulnerable');
        $moreCount = count($pendingCves) - 1;
        $badgeText = '⚠️ ' . $tag . ($moreCount > 0 ? " (+$moreCount)" : '');
        $cvssVal = !empty($primary['cvss']) ? ' • CVSS ' . $primary['cvss'] : '';

        return '<span class="pill sec-badge-interactive" style="background:#3c181a;color:#f85149;border:1px solid #da3633;font-size:0.75rem;padding:2px 8px;cursor:pointer" '
            . 'onclick="openServicePatchModal(\'' . h($unit) . '\')" '
            . 'onmouseenter="showSecTooltip(this, \'' . h($unit) . '\', \'' . h($v['full']) . '\', true)" '
            . 'onmouseleave="hideSecTooltip()"'
            . ' title="Vulnerable to ' . $tag . $cvssVal . '">'
            . $badgeText
            . '</span>';
    }

    if (!empty($sec['has_patch'])) {
        $cve = !empty($sec['cve']) ? $sec['cve'] : 'Patch Available';
        return '<span class="pill sec-badge-interactive" style="background:#3c181a;color:#f85149;border:1px solid #da3633;font-size:0.75rem;padding:2px 8px;cursor:pointer" '
            . 'onclick="openServicePatchModal(\'' . h($unit) . '\')" '
            . 'onmouseenter="showSecTooltip(this, \'' . h($unit) . '\', \'' . h($v['full']) . '\', true)" '
            . 'onmouseleave="hideSecTooltip()">'
            . '⚠️ ' . h($cve)
            . '</span>';
    }

    if (!empty($audits)) {
        return '<span class="pill ok sec-badge-interactive" style="background:#1b4728;color:#56d364;font-size:0.75rem;padding:2px 8px;border:1px solid #23863644;cursor:pointer" '
            . 'onclick="openServicePatchModal(\'' . h($unit) . '\')" '
            . 'onmouseenter="showSecTooltip(this, \'' . h($unit) . '\', \'' . h($v['full']) . '\', false)" '
            . 'onmouseleave="hideSecTooltip()">'
            . '🛡️ Patched'
            . '</span>';
    }

    return '<span class="pill sec-badge-interactive" style="background:#161b22;color:#8b949e;border:1px solid #30363d;font-size:0.75rem;padding:2px 8px;cursor:pointer" '
        . 'onclick="openServicePatchModal(\'' . h($unit) . '\')" '
        . 'onmouseenter="showSecTooltip(this, \'' . h($unit) . '\', \'' . h($v['full']) . '\', false)" '
        . 'onmouseleave="hideSecTooltip()">'
        . '🛡️ Monitored'
        . '</span>';
}
?>

<!-- Top Metric Header -->
<div class="card" style="margin-bottom:16px">
    <div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:12px">
        <div>
            <h2 style="margin:0;display:flex;align-items:center;gap:10px;flex-wrap:wrap">
                ⚙️ Service Manager
                <span class="pill ok" style="font-size:0.8rem;text-transform:none">systemd architecture</span>
                <span id="headerPatchedBadge" class="pill ok" style="font-size:0.8rem;text-transform:none;background:#1b4728;color:#56d364;border:1px solid #23863666">
                    🛡️ <?= $patchedServicesCount ?> of <?= $totalMonitoredUnits ?> Patched
                </span>
            </h2>
            <p style="margin:4px 0 0 0;font-size:0.88rem;color:#8b949e">
                Inspect, control, and monitor live daemons. Distinguishes <b>services belonging to us</b> (WTC Platform &amp; Web Stack) from <b>system services running on the Linux kernel / OS</b>.
            </p>
        </div>
        <div style="display:flex;gap:8px;align-items:center">
            <button type="button" class="btn" id="btnRefreshServices" onclick="refreshServicesTelemetry(this)" title="Refresh live status from systemd">
                <span class="refresh-icon">🔄</span> Refresh
            </button>
        </div>
    </div>

    <!-- Summary Stats Bar -->
    <div class="grid3" style="margin-top:16px;grid-template-columns:repeat(auto-fit, minmax(130px, 1fr));gap:10px">
        <div class="card" style="padding:12px;text-align:center;background:#11171f;border-color:#30363d">
            <div style="font-size:1.4rem;font-weight:700;color:#58a6ff" id="statTotal"><?= (int)$summary['total'] ?></div>
            <div style="font-size:0.75rem;color:#8b949e;text-transform:uppercase;letter-spacing:0.5px">Total Units</div>
        </div>
        <div class="card" style="padding:12px;text-align:center;background:#11171f;border-color:#238636">
            <div style="font-size:1.4rem;font-weight:700;color:#3fb950" id="statRunning"><?= (int)$summary['running'] ?></div>
            <div style="font-size:0.75rem;color:#8b949e;text-transform:uppercase;letter-spacing:0.5px">Active Running</div>
        </div>
        <div class="card" style="padding:12px;text-align:center;background:#11171f;border-color:#30363d">
            <div style="font-size:1.4rem;font-weight:700;color:#8b949e" id="statStopped"><?= (int)$summary['stopped'] ?></div>
            <div style="font-size:0.75rem;color:#8b949e;text-transform:uppercase;letter-spacing:0.5px">Inactive / Stopped</div>
        </div>
        <div class="card" style="padding:12px;text-align:center;background:#11171f;border-color:<?= !empty($summary['failed']) ? '#da3633' : '#30363d' ?>">
            <div style="font-size:1.4rem;font-weight:700;color:<?= !empty($summary['failed']) ? '#f85149' : '#8b949e' ?>" id="statFailed"><?= (int)$summary['failed'] ?></div>
            <div style="font-size:0.75rem;color:#8b949e;text-transform:uppercase;letter-spacing:0.5px">Failed Units</div>
        </div>
        <div class="card" style="padding:12px;text-align:center;background:#11171f;border-color:#1f6feb">
            <div style="font-size:1.4rem;font-weight:700;color:#58a6ff" id="statOurs"><?= (int)count($ourServices) ?></div>
            <div style="font-size:0.75rem;color:#8b949e;text-transform:uppercase;letter-spacing:0.5px">⚡ Our Services</div>
        </div>
        <div class="card" style="padding:12px;text-align:center;background:#11171f;border-color:#d29922">
            <div style="font-size:1.4rem;font-weight:700;color:#e3b341" id="statKernel"><?= (int)count($systemServices) ?></div>
            <div style="font-size:0.75rem;color:#8b949e;text-transform:uppercase;letter-spacing:0.5px">🐧 Kernel &amp; OS</div>
        </div>
    </div>
</div>

<!-- ============================================================== -->
<!-- SECURITY & VULNERABILITY CENTER (CVE, RCE & PATCH MANAGER)      -->
<!-- ============================================================== -->
<div class="card" style="margin-bottom:16px;border-color:<?= h($secReport['grade_color'] ?? '#3fb950') ?>66;background:linear-gradient(180deg, #11171f 0%, #0d1117 100%)">
    <div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:14px">
        <div style="display:flex;align-items:center;gap:14px">
            <div id="secGradeBox" style="width:52px;height:52px;border-radius:10px;background:<?= h($secReport['grade_color'] ?? '#3fb950') ?>22;border:2px solid <?= h($secReport['grade_color'] ?? '#3fb950') ?>;display:flex;flex-direction:column;align-items:center;justify-content:center">
                <span id="secGradeLetter" style="font-size:1.4rem;font-weight:800;color:<?= h($secReport['grade_color'] ?? '#3fb950') ?>;line-height:1"><?= h($secReport['grade'] ?? 'A') ?></span>
                <span id="secGradeSubLabel" style="font-size:0.6rem;text-transform:uppercase;color:#8b949e;letter-spacing:0.5px">Grade</span>
            </div>
            <div>
                <h3 style="margin:0;display:flex;align-items:center;gap:8px">
                    🛡️ Security &amp; Vulnerability Center
                    <span id="secGradeBadge" class="pill" style="font-size:0.75rem;background:<?= h($secReport['grade_color'] ?? '#3fb950') ?>22;color:<?= h($secReport['grade_color'] ?? '#3fb950') ?>;border:1px solid <?= h($secReport['grade_color'] ?? '#3fb950') ?>66">
                        <?= h($secReport['grade_label'] ?? 'Secure') ?>
                    </span>
                </h3>
                <p style="margin:4px 0 0 0;font-size:0.86rem;color:#8b949e">
                    Real-time detection of RCE vulnerabilities, service CVEs, network port exposures, and insecure application configurations.
                </p>
            </div>
        </div>
        <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap">
            <button type="button" class="btn" id="btnScanSec" onclick="scanVulnerabilities(this)" title="Iteratively scan every service daemon against open source CVE feeds">
                <span class="refresh-icon">🔍</span> Scan Vulnerabilities
            </button>
            <button type="button" class="btn-pri" style="background:#238636;border-color:#2ea043" onclick="openPatchAllModal()" title="Apply all pending security updates across all services">
                ⚡ Patch All Services
            </button>
            <button type="button" class="btn" id="btnToggleIssues" onclick="toggleSecurityDetails()" style="border-color:#f8514966;color:#f85149;display:<?= !empty($secReport['issues']) ? 'inline-block' : 'none' ?>">
                ⚠️ View Advisories (<?= count($secReport['issues'] ?? []) ?>)
            </button>
        </div>
    </div>

    <!-- Security Metric Stats -->
    <div class="grid3" style="margin-top:14px;grid-template-columns:repeat(auto-fit, minmax(130px, 1fr));gap:10px">
        <div class="card" style="padding:10px;text-align:center;background:#090d13;border-color:<?= (int)($secReport['total_vulnerabilities'] ?? 0) > 0 ? '#da363366' : '#23863644' ?>">
            <div id="metricTotalVulns" style="font-size:1.3rem;font-weight:700;color:<?= (int)($secReport['total_vulnerabilities'] ?? 0) > 0 ? '#f85149' : '#3fb950' ?>">
                <?= (int)($secReport['total_vulnerabilities'] ?? 0) ?>
            </div>
            <div style="font-size:0.72rem;color:#8b949e;text-transform:uppercase">Vulnerabilities</div>
        </div>
        <div class="card" style="padding:10px;text-align:center;background:#090d13;border-color:<?= (int)($secReport['critical_count'] ?? 0) > 0 ? '#da3633' : '#30363d' ?>">
            <div id="metricCriticalCves" style="font-size:1.3rem;font-weight:700;color:<?= (int)($secReport['critical_count'] ?? 0) > 0 ? '#f85149' : '#8b949e' ?>">
                <?= (int)($secReport['critical_count'] ?? 0) ?>
            </div>
            <div style="font-size:0.72rem;color:#8b949e;text-transform:uppercase">Critical CVEs</div>
        </div>
        <div class="card" style="padding:10px;text-align:center;background:#090d13;border-color:<?= (int)($secReport['high_count'] ?? 0) > 0 ? '#db6d28' : '#30363d' ?>">
            <div id="metricHighSev" style="font-size:1.3rem;font-weight:700;color:<?= (int)($secReport['high_count'] ?? 0) > 0 ? '#ff7b72' : '#8b949e' ?>">
                <?= (int)($secReport['high_count'] ?? 0) ?>
            </div>
            <div style="font-size:0.72rem;color:#8b949e;text-transform:uppercase">High Severity</div>
        </div>
        <div class="card" style="padding:10px;text-align:center;background:#090d13;border-color:<?= (int)($secReport['medium_count'] ?? 0) > 0 ? '#d29922' : '#30363d' ?>">
            <div id="metricMediumSev" style="font-size:1.3rem;font-weight:700;color:<?= (int)($secReport['medium_count'] ?? 0) > 0 ? '#e3b341' : '#8b949e' ?>">
                <?= (int)($secReport['medium_count'] ?? 0) ?>
            </div>
            <div style="font-size:0.72rem;color:#8b949e;text-transform:uppercase">Medium / Warnings</div>
        </div>
        <div class="card" style="padding:10px;text-align:center;background:#090d13;border-color:#23863666">
            <div id="metricPatchedCount" style="font-size:1.3rem;font-weight:700;color:#3fb950">
                <?= $patchedServicesCount ?> <span id="metricPatchedTotal" style="font-size:0.8rem;color:#8b949e;font-weight:normal">/ <?= $totalMonitoredUnits ?></span>
            </div>
            <div style="font-size:0.72rem;color:#8b949e;text-transform:uppercase">Patched Services</div>
        </div>
        <div class="card" style="padding:10px;text-align:center;background:#090d13;border-color:#30363d">
            <div id="metricLastScan" style="font-size:0.9rem;font-weight:600;color:#c9d1d9;margin-top:4px">
                <?= !empty($secReport['timestamp']) ? date('H:i:s', strtotime($secReport['timestamp'])) : date('H:i:s') ?>
            </div>
            <div style="font-size:0.72rem;color:#8b949e;text-transform:uppercase">Last Scan</div>
        </div>
    </div>

    <!-- Collapsible Security Issues & 1-Click Remediation Panel -->
    <div id="securityIssuesPanel" style="display:<?= !empty($secReport['issues']) ? 'block' : 'none' ?>;margin-top:16px;border-top:1px solid #30363d;padding-top:14px">
        <h4 style="margin:0 0 10px 0;font-size:0.92rem;color:#e6edf3;display:flex;align-items:center;gap:6px">
            <span>🔍</span> Detected Security Advisories &amp; System Hardening Recommendations
        </h4>

        <div id="noSecurityIssuesMsg" style="display:<?= empty($secReport['issues']) ? 'block' : 'none' ?>;padding:12px;background:#161b22;border:1px solid #30363d;border-radius:6px;color:#8b949e;font-size:0.86rem">
            ✅ No security vulnerabilities or unpatched service CVEs detected on this system.
        </div>
        <div id="securityIssuesList" style="display:<?= !empty($secReport['issues']) ? 'flex' : 'none' ?>;flex-direction:column;gap:10px">
                <?php foreach ($secReport['issues'] as $issue): 
                    $sev = strtolower((string)($issue['severity'] ?? 'low'));
                    $sevBg = '#161b22'; $sevColor = '#8b949e'; $sevBorder = '#30363d';
                    if ($sev === 'critical') { $sevBg = '#490202'; $sevColor = '#ff7b72'; $sevBorder = '#f85149'; }
                    elseif ($sev === 'high') { $sevBg = '#3c181a'; $sevColor = '#f85149'; $sevBorder = '#da3633'; }
                    elseif ($sev === 'medium') { $sevBg = '#2b220d'; $sevColor = '#d29922'; $sevBorder = '#bb8009'; }
                    elseif ($sev === 'low') { $sevBg = '#0c2d6b'; $sevColor = '#79c0ff'; $sevBorder = '#1f6feb'; }

                    $catLabel = strtoupper(str_replace('_', ' ', (string)($issue['category'] ?? 'SYSTEM')));
                    $cardUnit = $issue['unit'] ?? (preg_match('/^patch_(.+)$/', (string)($issue['id'] ?? ''), $pm) ? $pm[1] : '');
                ?>
                    <div class="sec-advisory-card" data-advisory-unit="<?= h($cardUnit) ?>" data-severity="<?= h($sev) ?>" style="background:#090d13;border:1px solid <?= $sevBorder ?>66;border-radius:8px;padding:12px;display:flex;justify-content:space-between;align-items:flex-start;flex-wrap:wrap;gap:12px">
                        <div style="flex:1;min-width:280px">
                            <div style="display:flex;align-items:center;gap:8px;margin-bottom:4px;flex-wrap:wrap">
                                <span class="pill" style="background:<?= $sevBg ?>;color:<?= $sevColor ?>;border:1px solid <?= $sevBorder ?>;font-size:0.72rem;padding:2px 8px;font-weight:bold">
                                    <?= strtoupper($sev) ?>
                                </span>
                                <span class="pill" style="background:#21262d;color:#8b949e;font-size:0.7rem;padding:1px 6px">
                                    <?= h($catLabel) ?>
                                </span>
                                <b style="font-size:0.92rem;color:#e6edf3"><?= h($issue['title'] ?? 'Security Advisory') ?></b>
                            </div>
                            <p style="margin:4px 0 6px 0;font-size:0.84rem;color:#c9d1d9;line-height:1.4">
                                <?= h($issue['desc'] ?? '') ?>
                            </p>
                            <div style="font-size:0.8rem;color:#8b949e;display:flex;align-items:center;gap:6px">
                                <span style="color:#58a6ff">💡 Guidance:</span> <?= h($issue['remediation'] ?? 'Review system service settings.') ?>
                            </div>
                        </div>

                        <?php if (!empty($issue['can_remediate']) && !empty($issue['remediation_id'])): ?>
                            <div style="white-space:nowrap;align-self:center">
                                <?= form('security_remediate', ['rule' => $issue['remediation_id'], 'back' => 'services'], '🛡️ Fix Issue Now', 'btn-pri', 'Apply automated security hardening for: ' . ($issue['title'] ?? '') . '?') ?>
                            </div>
                        <?php endif; ?>
                    </div>
                <?php endforeach; ?>
            </div>
    </div>

    <!-- Live Multi-Source CVE Threat Intelligence Gateway -->
    <div style="margin-top:16px;border-top:1px solid #30363d;padding-top:14px">
        <div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:10px;margin-bottom:10px">
            <div>
                <h4 style="margin:0;font-size:0.92rem;color:#e6edf3;display:flex;align-items:center;gap:8px">
                    <span>🌐</span> Live Multi-Source CVE Threat Intelligence Gateway
                </h4>
                <div style="font-size:0.78rem;color:#8b949e;margin-top:2px">
                    Query live vulnerability intelligence feeds (Google OSV, Shodan CVEDB, FIRST EPSS, NVD, CISA KEV) across all services.
                </div>
            </div>
            <div style="display:flex;gap:6px;align-items:center">
                <span class="pill" style="font-size:0.7rem;background:#161b22;color:#7ee787;border:1px solid #23863644">● Google OSV</span>
                <span class="pill" style="font-size:0.7rem;background:#161b22;color:#79c0ff;border:1px solid #1f6feb44">● Shodan CVEDB</span>
                <span class="pill" style="font-size:0.7rem;background:#161b22;color:#d2a8ff;border:1px solid #a371f744">● FIRST EPSS</span>
            </div>
        </div>
        <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap">
            <input type="text" id="cveQueryInput" placeholder="Enter CVE ID (e.g. CVE-2024-6387, CVE-2023-44487, CVE-2024-4577)..."
                style="flex:1;min-width:260px;background:#090d13;border:1px solid #30363d;border-radius:6px;padding:7px 12px;color:#e6edf3;font-size:0.84rem;font-family:monospace">
            <button type="button" class="btn-pri" id="btnQueryCve" onclick="queryLiveCveIntelligence()" style="background:#1f6feb;border-color:#388bfd">
                🔍 Query Intelligence
            </button>
            <button type="button" class="btn" onclick="lookupQuickCve('CVE-2024-6387')" style="font-size:0.76rem;padding:6px 10px">
                OpenSSH regreSSHion
            </button>
            <button type="button" class="btn" onclick="lookupQuickCve('CVE-2023-44487')" style="font-size:0.76rem;padding:6px 10px">
                HTTP/2 Rapid Reset
            </button>
            <button type="button" class="btn" onclick="lookupQuickCve('CVE-2024-4577')" style="font-size:0.76rem;padding:6px 10px">
                PHP CGI RCE
            </button>
        </div>
        <div id="cveQueryResult" style="display:none;margin-top:12px;background:#090d13;border:1px solid #30363d;border-radius:6px;padding:12px;font-size:0.85rem">
            <!-- Populated dynamically via JS -->
        </div>
    </div>
</div>

<!-- Interactive Toolbar: Filter by Category, Status, and Search -->
<div class="card" style="margin-bottom:16px;padding:12px 16px">
    <div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:12px">
        <!-- Search Input -->
        <div style="position:relative;flex:1;min-width:260px">
            <input type="text" id="serviceSearchInput" placeholder="🔍 Filter services by name, unit, or description..."
                style="width:100%;padding:8px 32px 8px 12px;background:#090d13;border:1px solid #30363d;border-radius:6px;color:#e6edf3;font-size:0.9rem">
            <button type="button" id="clearSearchBtn" onclick="clearServiceSearch()"
                style="display:none;position:absolute;right:8px;top:50%;transform:translateY(-50%);background:none;border:none;color:#8b949e;cursor:pointer;font-size:1rem">✕</button>
        </div>

        <!-- Category View Switcher -->
        <div style="display:flex;gap:4px;background:#090d13;padding:3px;border-radius:8px;border:1px solid #21262d">
            <button type="button" class="btn-filter on" data-category="all" onclick="setCategoryFilter('all', this)">
                All (<?= (int)$summary['total'] ?>)
            </button>
            <button type="button" class="btn-filter" data-category="ours" onclick="setCategoryFilter('ours', this)">
                ⚡ Our Services (<?= (int)count($ourServices) ?>)
            </button>
            <button type="button" class="btn-filter" data-category="system" onclick="setCategoryFilter('system', this)">
                🐧 Kernel &amp; OS (<?= (int)count($systemServices) ?>)
            </button>
        </div>

        <!-- Status Filter -->
        <div style="display:flex;gap:4px;background:#090d13;padding:3px;border-radius:8px;border:1px solid #21262d">
            <button type="button" class="btn-filter on" data-status="all" onclick="setStatusFilter('all', this)">
                All Status
            </button>
            <button type="button" class="btn-filter" data-status="running" onclick="setStatusFilter('running', this)">
                🟢 Running
            </button>
            <button type="button" class="btn-filter" data-status="stopped" onclick="setStatusFilter('stopped', this)">
                ⚪ Stopped
            </button>
        </div>
    </div>
</div>

<!-- ============================================================== -->
<!-- SECTION 1: SERVICES THAT BELONG TO US (WTC Platform & Stack)   -->
<!-- ============================================================== -->
<div id="sectionOurs" class="service-section" data-section="ours" style="margin-bottom:24px">
    <div style="display:flex;align-items:center;gap:12px;margin-bottom:12px;border-bottom:1px solid #21262d;padding-bottom:8px">
        <h3 style="margin:0;display:flex;align-items:center;gap:8px;color:#58a6ff">
            ⚡ Services That Belong To Us
            <span class="pill ok" style="font-size:0.75rem;padding:2px 8px">Application &amp; Platform</span>
        </h3>
        <span style="font-size:0.82rem;color:#8b949e">Custom WTC systemd services and the active web application hosting stack</span>
    </div>

    <!-- 1A: WTC Core Platform Daemons -->
    <div style="margin-bottom:20px">
        <h4 style="margin:0 0 8px 0;font-size:0.92rem;color:#79c0ff;display:flex;align-items:center;gap:6px">
            <span>🛡️</span> WTC Core Platform Daemons (PiLab Architecture)
        </h4>
        <div class="services-table-wrapper card" style="padding:0;overflow-x:auto">
            <table class="simple-table service-table" style="margin:0">
                <thead>
                    <tr style="background:#11171f;border-bottom:1px solid #30363d">
                        <th style="width:20%">Service / Daemon</th>
                        <th style="width:14%">Status</th>
                        <th style="width:11%">Boot State</th>
                        <th style="width:16%">Security &amp; CVE Check</th>
                        <th style="width:21%">Description &amp; Role</th>
                        <th style="width:18%;text-align:right">Actions</th>
                    </tr>
                </thead>
                <tbody>
                    <?php foreach ($wtcPlatform as $s): 
                        $vInfo = get_service_version($s['unit'], $serviceSecurityMap);
                    ?>
                        <tr class="service-row" data-category="ours" data-unit="<?= h($s['unit']) ?>"
                            data-version="<?= h($vInfo['full']) ?>" data-short-version="<?= h($vInfo['short']) ?>"
                            data-name="<?= h(strtolower($s['name'])) ?>" data-desc="<?= h(strtolower($s['desc'])) ?>"
                            data-running="<?= !empty($s['is_running']) ? '1' : '0' ?>"
                            data-failed="<?= !empty($s['is_failed']) ? '1' : '0' ?>">
                            <td>
                                <div style="display:flex;flex-direction:column;gap:3px">
                                    <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
                                        <b style="font-size:0.92rem;color:#e6edf3"><?= h($s['name']) ?></b>
                                        <?= service_version_badge($s['unit'], $serviceSecurityMap) ?>
                                    </div>
                                    <code style="font-size:0.78rem;color:#79c0ff"><?= h($s['unit']) ?><?php $pinRow = service_pin_info($s['unit']); if (!empty($pinRow['source_build']) && !empty($pinRow['version'])): ?> <span style="color:#d2a8ff">(running custom <?= h($pinRow['version']) ?>)</span><?php endif; ?></code>
                                </div>
                            </td>
                            <td><?= service_status_badge($s) ?></td>
                            <td><?= service_boot_badge($s) ?></td>
                            <td>
                                <div style="display:flex;flex-direction:column;gap:3px">
                                    <div style="display:flex;align-items:center;gap:6px;flex-wrap:nowrap">
                                        <span id="sec-badge-<?= h($s['unit']) ?>">
                                            <?= service_security_badge($s['unit'], $serviceSecurityMap, $secReport['issues'] ?? []) ?>
                                        </span>
                                        <button type="button" class="btn btn-row-check-cve" id="btn-cve-check-<?= h($s['unit']) ?>"
                                            onclick="checkServiceRowCve('<?= h($s['unit']) ?>', this)"
                                            style="padding:2px 7px;font-size:0.72rem;border-color:#30363d;white-space:nowrap"
                                            title="Query open source CVE feeds (OSV, Ubuntu, Debian, EPSS) for <?= h($s['unit']) ?>">
                                            🔍 Check
                                        </button>
                                    </div>
                                    <div style="font-size:0.70rem;color:#8b949e;display:flex;align-items:center;gap:4px">
                                        <span style="opacity:0.6">🕒</span>
                                        <span id="sec-time-<?= h($s['unit']) ?>">
                                            <?php 
                                                $svcSec = $serviceSecurityMap[$s['unit']] ?? $serviceSecurityMap[preg_replace('/\.service$/', '', $s['unit'])] ?? null;
                                                if (!empty($svcSec['last_scanned'])) {
                                                    echo 'Scanned ' . h($svcSec['last_scanned']);
                                                } elseif (!empty($secReport['timestamp'])) {
                                                    echo 'Scanned ' . date('H:i:s', strtotime($secReport['timestamp']));
                                                } else {
                                                    echo 'Not scanned';
                                                }
                                            ?>
                                        </span>
                                    </div>
                                </div>
                            </td>
                            <td style="font-size:0.84rem;color:#8b949e"><?= h($s['desc']) ?></td>
                            <td style="text-align:right;white-space:nowrap">
                                <div style="display:inline-flex;gap:4px;align-items:center">
                                    <button type="button" class="btn" style="padding:3px 8px;font-size:0.75rem"
                                        onclick="showServiceJournalLogs('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>')">📜 Logs</button>
                                    <button type="button" class="btn" style="padding:3px 8px;font-size:0.75rem;border-color:#388bfd44;color:#58a6ff"
                                        onclick="openServicePatchModal('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>')">🛡️ Patch</button>
                                    <button type="button" class="btn btn-upgrade-service" id="btn-upgrade-<?= h($s['unit']) ?>"
                                        style="padding:3px 8px;font-size:0.75rem;border-color:#2ea04366;color:#3fb950"
                                        onclick="upgradeServiceToLatest('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>', this)"
                                        title="Upgrade <?= h($s['unit']) ?> to the latest available version">⬆️ Upgrade</button>
                                    <?php if (service_is_stack_unit($s['unit'])): ?>
                                    <button type="button" class="btn btn-versions-service" id="btn-versions-<?= h($s['unit']) ?>"
                                        style="padding:3px 8px;font-size:0.75rem;border-color:#a371f766;color:#d2a8ff"
                                        onclick="openServiceVersionsModal('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>')"
                                        title="Choose a specific version (upgrade or downgrade)">🔀 Versions<?= service_pin_info($s['unit']) ? ' 📌' : '' ?></button>
                                    <?php endif; ?>
                                    <?php if (!empty($s['is_running'])): ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'restart'], '🔄 Restart', 'btn', 'Restart service ' . $s['unit'] . '?') ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'stop'], '⏹ Stop', 'btn-ctrl danger', 'Stop service ' . $s['unit'] . '?') ?>
                                    <?php else: ?>
                                        <?php if (!empty($s['is_failed'])): ?>
                                            <button type="button" class="btn" style="padding:3px 8px;font-size:0.75rem;border-color:#d2992266;color:#f2cc60"
                                                onclick="repairServiceUnit('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>', this)"
                                                title="Diagnose and repair failed service <?= h($s['unit']) ?>">🔧 Repair</button>
                                        <?php endif; ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'start'], '▶ Start', 'btn-pri', 'Start service ' . $s['unit'] . '?') ?>
                                    <?php endif; ?>
                                    <?php if (($s['enabled'] ?? '') === 'enabled'): ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'disable'], 'Disable', 'btn-ctrl', 'Disable auto-start on boot for ' . $s['unit'] . '?') ?>
                                    <?php elseif (($s['enabled'] ?? '') === 'disabled'): ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'enable'], 'Enable', 'btn-ctrl', 'Enable auto-start on boot for ' . $s['unit'] . '?') ?>
                                    <?php endif; ?>
                                </div>
                            </td>
                        </tr>
                    <?php endforeach; ?>
                </tbody>
            </table>
        </div>
    </div>

    <!-- 1B: Application Web Stack Daemons -->
    <div>
        <h4 style="margin:0 0 8px 0;font-size:0.92rem;color:#7ee787;display:flex;align-items:center;gap:6px">
            <span>🌐</span> Application Web Stack Daemons (Web, PHP, DB &amp; Networking)
        </h4>
        <div class="services-table-wrapper card" style="padding:0;overflow-x:auto">
            <table class="simple-table service-table" style="margin:0">
                <thead>
                    <tr style="background:#11171f;border-bottom:1px solid #30363d">
                        <th style="width:20%">Stack Daemon</th>
                        <th style="width:14%">Status</th>
                        <th style="width:11%">Boot State</th>
                        <th style="width:16%">Security &amp; CVE Check</th>
                        <th style="width:21%">Description &amp; Role</th>
                        <th style="width:18%;text-align:right">Actions</th>
                    </tr>
                </thead>
                <tbody>
                    <?php foreach ($webStack as $s): 
                        $vInfo = get_service_version($s['unit'], $serviceSecurityMap);
                    ?>
                        <tr class="service-row" data-category="ours" data-unit="<?= h($s['unit']) ?>"
                            data-version="<?= h($vInfo['full']) ?>" data-short-version="<?= h($vInfo['short']) ?>"
                            data-name="<?= h(strtolower($s['name'])) ?>" data-desc="<?= h(strtolower($s['desc'])) ?>"
                            data-running="<?= !empty($s['is_running']) ? '1' : '0' ?>"
                            data-failed="<?= !empty($s['is_failed']) ? '1' : '0' ?>">
                            <td>
                                <div style="display:flex;flex-direction:column;gap:3px">
                                    <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
                                        <b style="font-size:0.92rem;color:#e6edf3"><?= h($s['name']) ?></b>
                                        <?= service_version_badge($s['unit'], $serviceSecurityMap) ?>
                                    </div>
                                    <code style="font-size:0.78rem;color:#7ee787"><?= h($s['unit']) ?></code>
                                </div>
                            </td>
                            <td><?= service_status_badge($s) ?></td>
                            <td><?= service_boot_badge($s) ?></td>
                            <td>
                                <div style="display:flex;flex-direction:column;gap:3px">
                                    <div style="display:flex;align-items:center;gap:6px;flex-wrap:nowrap">
                                        <span id="sec-badge-<?= h($s['unit']) ?>">
                                            <?= service_security_badge($s['unit'], $serviceSecurityMap, $secReport['issues'] ?? []) ?>
                                        </span>
                                        <button type="button" class="btn btn-row-check-cve" id="btn-cve-check-<?= h($s['unit']) ?>"
                                            onclick="checkServiceRowCve('<?= h($s['unit']) ?>', this)"
                                            style="padding:2px 7px;font-size:0.72rem;border-color:#30363d;white-space:nowrap"
                                            title="Query open source CVE feeds (OSV, Ubuntu, Debian, EPSS) for <?= h($s['unit']) ?>">
                                            🔍 Check
                                        </button>
                                    </div>
                                    <div style="font-size:0.70rem;color:#8b949e;display:flex;align-items:center;gap:4px">
                                        <span style="opacity:0.6">🕒</span>
                                        <span id="sec-time-<?= h($s['unit']) ?>">
                                            <?php 
                                                $svcSec = $serviceSecurityMap[$s['unit']] ?? $serviceSecurityMap[preg_replace('/\.service$/', '', $s['unit'])] ?? null;
                                                if (!empty($svcSec['last_scanned'])) {
                                                    echo 'Scanned ' . h($svcSec['last_scanned']);
                                                } elseif (!empty($secReport['timestamp'])) {
                                                    echo 'Scanned ' . date('H:i:s', strtotime($secReport['timestamp']));
                                                } else {
                                                    echo 'Not scanned';
                                                }
                                            ?>
                                        </span>
                                    </div>
                                </div>
                            </td>
                            <td style="font-size:0.84rem;color:#8b949e"><?= h($s['desc']) ?></td>
                            <td style="text-align:right;white-space:nowrap">
                                <div style="display:inline-flex;gap:4px;align-items:center">
                                    <button type="button" class="btn" style="padding:3px 8px;font-size:0.75rem"
                                        onclick="showServiceJournalLogs('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>')">📜 Logs</button>
                                    <button type="button" class="btn" style="padding:3px 8px;font-size:0.75rem;border-color:#388bfd44;color:#58a6ff"
                                        onclick="openServicePatchModal('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>')">🛡️ Patch</button>
                                    <button type="button" class="btn btn-upgrade-service" id="btn-upgrade-<?= h($s['unit']) ?>"
                                        style="padding:3px 8px;font-size:0.75rem;border-color:#2ea04366;color:#3fb950"
                                        onclick="upgradeServiceToLatest('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>', this)"
                                        title="Upgrade <?= h($s['unit']) ?> to the latest available version">⬆️ Upgrade</button>
                                    <?php if (service_is_stack_unit($s['unit'])): ?>
                                    <button type="button" class="btn btn-versions-service" id="btn-versions-<?= h($s['unit']) ?>"
                                        style="padding:3px 8px;font-size:0.75rem;border-color:#a371f766;color:#d2a8ff"
                                        onclick="openServiceVersionsModal('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>')"
                                        title="Choose a specific version (upgrade or downgrade)">🔀 Versions<?= service_pin_info($s['unit']) ? ' 📌' : '' ?></button>
                                    <?php endif; ?>
                                    <?php if (!empty($s['is_running'])): ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'restart'], '🔄 Restart', 'btn', 'Restart ' . $s['unit'] . '?') ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'stop'], '⏹ Stop', 'btn-ctrl danger', 'Stop ' . $s['unit'] . '?') ?>
                                    <?php else: ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'start'], '▶ Start', 'btn-pri', 'Start ' . $s['unit'] . '?') ?>
                                    <?php endif; ?>
                                    <?php if (($s['enabled'] ?? '') === 'enabled'): ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'disable'], 'Disable', 'btn-ctrl', 'Disable auto-start on boot for ' . $s['unit'] . '?') ?>
                                    <?php elseif (($s['enabled'] ?? '') === 'disabled'): ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'enable'], 'Enable', 'btn-ctrl', 'Enable auto-start on boot for ' . $s['unit'] . '?') ?>
                                    <?php endif; ?>
                                </div>
                            </td>
                        </tr>
                    <?php endforeach; ?>
                </tbody>
            </table>
        </div>
    </div>
</div>

<!-- ============================================================== -->
<!-- SECTION 2: SYSTEM SERVICES RUNNING ON THE KERNEL / OS          -->
<!-- ============================================================== -->
<div id="sectionSystem" class="service-section" data-section="system" style="margin-bottom:24px">
    <div style="display:flex;align-items:center;gap:12px;margin-bottom:12px;border-bottom:1px solid #21262d;padding-bottom:8px">
        <h3 style="margin:0;display:flex;align-items:center;gap:8px;color:#e3b341">
            🐧 System Services Running on the Kernel &amp; OS
            <span class="pill warn" style="font-size:0.75rem;padding:2px 8px;background:#2b220d;color:#d29922;border:1px solid #bb8009">Linux Kernel &amp; systemd Base</span>
        </h3>
        <span style="font-size:0.82rem;color:#8b949e">Hardware drivers, kernel event journal, networking stack, and operating system daemons</span>
    </div>

    <div class="services-table-wrapper card" style="padding:0;overflow-x:auto">
        <table class="simple-table service-table" style="margin:0">
            <thead>
                <tr style="background:#11171f;border-bottom:1px solid #30363d">
                    <th style="width:20%">Kernel / System Service</th>
                    <th style="width:14%">Subsystem Role</th>
                    <th style="width:12%">Status</th>
                    <th style="width:9%">Boot State</th>
                    <th style="width:15%">Security &amp; CVE Check</th>
                    <th style="width:15%">Description</th>
                    <th style="width:15%;text-align:right">Actions</th>
                </tr>
            </thead>
            <tbody>
                <?php foreach ($systemServices as $s): 
                    $vInfo = get_service_version($s['unit'], $serviceSecurityMap);
                    $roleLabel = 'System Daemon';
                    $roleColor = '#8b949e';
                    $roleBg = '#161b22';
                    $subType = (string)($s['type'] ?? '');
                    if ($subType === 'kernel_hardware') {
                        $roleLabel = 'Kernel & Hardware';
                        $roleColor = '#ff7b72';
                        $roleBg = '#3c181a';
                    } elseif ($subType === 'kernel_network') {
                        $roleLabel = 'OS Networking';
                        $roleColor = '#79c0ff';
                        $roleBg = '#0c2d6b';
                    } elseif ($subType === 'kernel_system') {
                        $roleLabel = 'OS Core & Auth';
                        $roleColor = '#d2a8ff';
                        $roleBg = '#271052';
                    }
                    $isCriticalKernel = in_array((string)$s['unit'], ['systemd-journald.service', 'systemd-udevd.service', 'dbus.service', 'systemd-logind.service'], true);
                ?>
                    <tr class="service-row" data-category="system" data-unit="<?= h($s['unit']) ?>"
                        data-version="<?= h($vInfo['full']) ?>" data-short-version="<?= h($vInfo['short']) ?>"
                        data-name="<?= h(strtolower($s['name'])) ?>" data-desc="<?= h(strtolower($s['desc'])) ?>"
                        data-running="<?= !empty($s['is_running']) ? '1' : '0' ?>"
                        data-failed="<?= !empty($s['is_failed']) ? '1' : '0' ?>">
                        <td>
                            <div style="display:flex;flex-direction:column;gap:3px">
                                <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">
                                    <b style="font-size:0.92rem;color:#e6edf3"><?= h($s['name']) ?></b>
                                    <?= service_version_badge($s['unit'], $serviceSecurityMap) ?>
                                </div>
                                <code style="font-size:0.78rem;color:#e3b341"><?= h($s['unit']) ?></code>
                            </div>
                        </td>
                        <td>
                            <span class="pill" style="background:<?= $roleBg ?>;color:<?= $roleColor ?>;font-size:0.75rem;padding:2px 8px;border:1px solid <?= $roleColor ?>44">
                                <?= h($roleLabel) ?>
                            </span>
                        </td>
                        <td><?= service_status_badge($s) ?></td>
                        <td><?= service_boot_badge($s) ?></td>
                        <td>
                            <div style="display:flex;flex-direction:column;gap:3px">
                                <div style="display:flex;align-items:center;gap:6px;flex-wrap:nowrap">
                                    <span id="sec-badge-<?= h($s['unit']) ?>">
                                        <?= service_security_badge($s['unit'], $serviceSecurityMap, $secReport['issues'] ?? []) ?>
                                    </span>
                                    <button type="button" class="btn btn-row-check-cve" id="btn-cve-check-<?= h($s['unit']) ?>"
                                        onclick="checkServiceRowCve('<?= h($s['unit']) ?>', this)"
                                        style="padding:2px 7px;font-size:0.72rem;border-color:#30363d;white-space:nowrap"
                                        title="Query open source CVE feeds (OSV, Ubuntu, Debian, EPSS) for <?= h($s['unit']) ?>">
                                        🔍 Check
                                    </button>
                                </div>
                                <div style="font-size:0.70rem;color:#8b949e;display:flex;align-items:center;gap:4px">
                                    <span style="opacity:0.6">🕒</span>
                                    <span id="sec-time-<?= h($s['unit']) ?>">
                                        <?php 
                                            $svcSec = $serviceSecurityMap[$s['unit']] ?? $serviceSecurityMap[preg_replace('/\.service$/', '', $s['unit'])] ?? null;
                                            if (!empty($svcSec['last_scanned'])) {
                                                echo 'Scanned ' . h($svcSec['last_scanned']);
                                            } elseif (!empty($secReport['timestamp'])) {
                                                echo 'Scanned ' . date('H:i:s', strtotime($secReport['timestamp']));
                                            } else {
                                                echo 'Not scanned';
                                            }
                                        ?>
                                    </span>
                                </div>
                            </div>
                        </td>
                        <td style="font-size:0.84rem;color:#8b949e"><?= h($s['desc']) ?></td>
                        <td style="text-align:right;white-space:nowrap">
                            <div style="display:inline-flex;gap:4px;align-items:center">
                                <button type="button" class="btn" style="padding:3px 8px;font-size:0.75rem"
                                    onclick="showServiceJournalLogs('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>')">📜 Logs</button>
                                <button type="button" class="btn" style="padding:3px 8px;font-size:0.75rem;border-color:#388bfd44;color:#58a6ff"
                                    onclick="openServicePatchModal('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>')">🛡️ Patch</button>
                                <button type="button" class="btn btn-upgrade-service" id="btn-upgrade-<?= h($s['unit']) ?>"
                                    style="padding:3px 8px;font-size:0.75rem;border-color:#2ea04366;color:#3fb950"
                                    onclick="upgradeServiceToLatest('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>', this)"
                                    title="Upgrade <?= h($s['unit']) ?> to the latest available version">⬆️ Upgrade</button>
                                    <?php if (service_is_stack_unit($s['unit'])): ?>
                                    <button type="button" class="btn btn-versions-service" id="btn-versions-<?= h($s['unit']) ?>"
                                        style="padding:3px 8px;font-size:0.75rem;border-color:#a371f766;color:#d2a8ff"
                                        onclick="openServiceVersionsModal('<?= h($s['unit']) ?>', '<?= h($s['name']) ?>')"
                                        title="Choose a specific version (upgrade or downgrade)">🔀 Versions<?= service_pin_info($s['unit']) ? ' 📌' : '' ?></button>
                                    <?php endif; ?>
                                <?php if (!empty($s['is_running'])): ?>
                                    <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'restart'], '🔄 Restart', 'btn', 'Restart kernel/system service ' . $s['unit'] . '?') ?>
                                    <?php if (!$isCriticalKernel): ?>
                                        <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'stop'], '⏹ Stop', 'btn-ctrl danger', 'Warning: Stopping system service ' . $s['unit'] . ' may affect OS behavior. Stop?') ?>
                                    <?php endif; ?>
                                <?php else: ?>
                                    <?= form('service_ctl', ['service' => $s['unit'], 'do' => 'start'], '▶ Start', 'btn-pri', 'Start system service ' . $s['unit'] . '?') ?>
                                <?php endif; ?>
                            </div>
                        </td>
                    </tr>
                <?php endforeach; ?>
            </tbody>
        </table>
    </div>
</div>

<!-- Empty Filter Message -->
<div id="serviceEmptyMsg" class="card" style="display:none;text-align:center;padding:32px;margin-bottom:16px">
    <div style="font-size:2rem;margin-bottom:8px">🔍</div>
    <h3 style="margin:0 0 6px 0;color:#c9d1d9">No matching services found</h3>
    <p style="margin:0;font-size:0.88rem;color:#8b949e">Try adjusting your keyword search query or clearing the category filter.</p>
    <button type="button" class="btn" style="margin-top:12px" onclick="clearServiceSearch()">Reset Search</button>
</div>

<!-- ============================================================== -->
<!-- SERVICE JOURNAL LOG VIEWER MODAL                               -->
<!-- ============================================================== -->
<div id="journalModal" class="modal-overlay" style="display:none">
    <div class="modal-card" style="max-width:850px;width:95%">
        <div style="display:flex;justify-content:space-between;align-items:center;border-bottom:1px solid #30363d;padding-bottom:12px;margin-bottom:14px">
            <div>
                <h3 id="journalModalTitle" style="margin:0;font-size:1.1rem;display:flex;align-items:center;gap:8px">
                    📜 Systemd Journal Log
                </h3>
                <code id="journalModalUnit" style="font-size:0.82rem;color:#79c0ff">service.unit</code>
            </div>
            <div style="display:flex;gap:8px;align-items:center">
                <select id="journalLineCount" onchange="reloadCurrentJournal()"
                    style="background:#090d13;border:1px solid #30363d;color:#e6edf3;padding:4px 8px;border-radius:4px;font-size:0.8rem">
                    <option value="30">30 lines</option>
                    <option value="50" selected>50 lines</option>
                    <option value="100">100 lines</option>
                    <option value="200">200 lines</option>
                </select>
                <button type="button" class="btn" style="padding:4px 10px;font-size:0.8rem" onclick="copyJournalOutput()">📋 Copy</button>
                <button type="button" class="btn" style="padding:4px 10px;font-size:0.8rem" onclick="closeJournalModal()">✕ Close</button>
            </div>
        </div>
        <div id="journalLoading" style="display:none;padding:24px;text-align:center;color:#8b949e">
            <span class="refresh-icon" style="display:inline-block;animation:spin 1s linear infinite">🔄</span> Fetching journalctl logs...
        </div>
        <pre id="journalOutput" style="background:#090d13;border:1px solid #30363d;border-radius:6px;padding:12px;max-height:480px;overflow-y:auto;font-family:monospace;font-size:0.82rem;line-height:1.45;color:#c9d1d9;white-space:pre-wrap;word-break:break-all"></pre>
        <div style="display:flex;justify-content:space-between;align-items:center;margin-top:12px;font-size:0.8rem;color:#8b949e">
            <span>Direct output from <code>journalctl -u &lt;unit&gt;</code></span>
            <button type="button" class="btn-pri" style="padding:4px 14px;font-size:0.82rem" onclick="closeJournalModal()">Done</button>
        </div>
    </div>
</div>

<!-- ============================================================== -->
<!-- FLOATING SECURITY & VULNERABILITY TOOLTIP                      -->
<!-- ============================================================== -->
<div id="secFloatingTooltip" style="display:none;position:fixed;z-index:10000;max-width:360px;width:max-content;background:#0d1117;border:1px solid #30363d;border-radius:8px;padding:12px;box-shadow:0 12px 28px rgba(0,0,0,0.85);pointer-events:none;font-size:0.82rem;line-height:1.45">
    <div style="display:flex;align-items:center;justify-content:space-between;margin-bottom:6px;border-bottom:1px solid #21262d;padding-bottom:6px;gap:8px">
        <b id="tooltipTitle" style="color:#e6edf3;font-size:0.86rem">Service Security</b>
        <span id="tooltipBadge" class="pill ok" style="font-size:0.7rem;padding:1px 6px">Patched</span>
    </div>
    <div id="tooltipVersion" style="color:#79c0ff;margin-bottom:6px;font-family:monospace;font-size:0.75rem">Installed: -</div>
    <div id="tooltipContent" style="color:#c9d1d9;margin-bottom:6px">
        <!-- Dynamic list of patched/pending CVEs -->
    </div>
    <div style="font-size:0.72rem;color:#8b949e;border-top:1px solid #21262d;padding-top:4px;display:flex;align-items:center;gap:4px">
        <span>💡 Click badge for complete vulnerability details</span>
    </div>
</div>

<!-- ============================================================== -->
<!-- SERVICE SECURITY PATCH & VULNERABILITY DETAILS MODAL            -->
<!-- ============================================================== -->
<div id="servicePatchModal" class="modal-overlay" style="display:none">
    <div class="modal-card" style="max-width:640px;width:95%;max-height:90vh;overflow-y:auto">
        <div style="display:flex;justify-content:space-between;align-items:center;border-bottom:1px solid #30363d;padding-bottom:12px;margin-bottom:14px">
            <div>
                <h3 id="patchModalTitle" style="margin:0;font-size:1.15rem;display:flex;align-items:center;gap:8px">
                    🛡️ Service Security &amp; Vulnerabilities
                </h3>
                <code id="patchModalUnit" style="font-size:0.82rem;color:#79c0ff">service.unit</code>
            </div>
            <button type="button" class="btn" style="padding:4px 10px;font-size:0.8rem" onclick="closeServicePatchModal()">✕ Close</button>
        </div>

        <div style="margin-bottom:14px;font-size:0.88rem;color:#c9d1d9;line-height:1.5">
            <!-- Active Remediation Alert Banner (e.g., LAN Port Exposure) -->
            <div id="patchModalAlertBanner" style="display:none;background:#21090a;border:1px solid #da3633;border-radius:8px;padding:12px;margin-bottom:14px;font-size:0.84rem;color:#f85149;line-height:1.45">
                <div style="font-weight:bold;margin-bottom:4px;display:flex;align-items:center;gap:6px">
                    <span style="font-size:1rem">⚠️</span> MariaDB Database Port 3306 Exposed to LAN
                </div>
                <div style="color:#c9d1d9;font-size:0.82rem;margin-bottom:6px">
                    MariaDB is listening on public interfaces instead of binding strictly to loopback (127.0.0.1).
                </div>
                <div style="color:#7ee787;font-size:0.78rem">
                    💡 <b>Automated Remediation:</b> Applying this patch writes <code>/etc/mysql/mariadb.conf.d/99-wtc-bind.cnf</code> with <code>bind-address = 127.0.0.1</code>, restarts MariaDB, and securely isolates port 3306 from unauthorized remote LAN access.
                </div>
            </div>

            <!-- Version & Status Overview Card -->
            <div style="background:#090d13;border:1px solid #30363d;border-radius:8px;padding:12px;margin-bottom:14px">
                <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:8px">
                    <span style="color:#8b949e">Target Unit:</span>
                    <b id="patchModalUnitName" style="color:#e6edf3">-</b>
                </div>
                <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:8px">
                    <span style="color:#8b949e">Installed Version:</span>
                    <code id="patchModalInstalledVer" style="color:#79c0ff;background:#161b22;padding:2px 6px;border-radius:4px;font-size:0.8rem">-</code>
                </div>
                <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:8px">
                    <span style="color:#8b949e">Security Status:</span>
                    <span id="patchModalStatus" class="pill ok" style="font-size:0.75rem">-</span>
                </div>
                <div id="patchModalCandidateRow" style="display:none;justify-content:space-between;align-items:center;margin-bottom:8px">
                    <span style="color:#f85149;font-weight:600">Pending Upgrade:</span>
                    <code id="patchModalCandidateVer" style="color:#f85149;background:#3c181a;padding:2px 6px;border-radius:4px;font-size:0.8rem">-</code>
                </div>
                <div style="display:flex;justify-content:space-between;align-items:center">
                    <span style="color:#8b949e">Operation:</span>
                    <span id="patchModalOpDesc" style="color:#58a6ff;font-family:monospace;font-size:0.78rem">apt-get upgrade &amp; reload unit</span>
                </div>
            </div>

            <div id="patchModalDiag" style="display:none;background:#2b220d;border:1px solid #bb8009;border-radius:8px;padding:10px 12px;margin-bottom:14px;font-size:0.82rem;color:#e3b341;line-height:1.45"></div>

            <!-- Vulnerabilities & Security Advisories Section -->
            <h4 style="margin:16px 0 8px 0;font-size:0.92rem;color:#e6edf3;display:flex;align-items:center;gap:6px">
                <span>🔍</span> Disclosed Vulnerabilities &amp; Mitigations
            </h4>
            <div id="patchModalAdvisories" style="display:flex;flex-direction:column;gap:8px;margin-bottom:16px">
                <!-- Populated dynamically via JS -->
            </div>
        </div>

        <form method="post" action="/?p=services" id="formServicePatch" class="no-spa">
            <input type="hidden" name="csrf" value="<?= csrf() ?>">
            <input type="hidden" name="action" value="service_patch">
            <input type="hidden" name="service" id="patchFormServiceInput" value="">
            <input type="hidden" name="back" value="services">
            <div style="display:flex;justify-content:flex-end;gap:8px;flex-wrap:wrap">
                <button type="button" class="btn" onclick="closeServicePatchModal()">Close</button>
                <button type="button" id="patchModalUpgradeBtn" class="btn" style="border-color:#2ea04366;color:#3fb950"
                    onclick="upgradeServiceToLatest(document.getElementById('patchFormServiceInput').value, document.getElementById('patchModalUnitName').innerText, this)">
                    ⬆️ Upgrade to Latest Version
                </button>
                <button type="submit" id="patchModalSubmitBtn" class="btn-pri" style="background:#238636;border-color:#2ea043">
                    🛡️ Apply Security Patch
                </button>
            </div>
        </form>
    </div>
</div>

<!-- ============================================================== -->
<!-- PATCH ALL SERVICES MODAL                                       -->
<!-- ============================================================== -->
<div id="patchAllModal" class="modal-overlay" style="display:none">
    <div class="modal-card" style="max-width:580px;width:95%">
        <div style="display:flex;justify-content:space-between;align-items:center;border-bottom:1px solid #30363d;padding-bottom:12px;margin-bottom:14px">
            <h3 style="margin:0;font-size:1.1rem;display:flex;align-items:center;gap:8px;color:#56d364">
                ⚡ Patch All Services &amp; Daemons
            </h3>
            <button type="button" id="btnPatchAllCloseTop" class="btn" style="padding:4px 10px;font-size:0.8rem" onclick="closePatchAllModal()">✕ Close</button>
        </div>

        <!-- Phase 1: Pre-run Confirmation & Pending Services Overview -->
        <div id="patchAllPreInfo">
            <div style="margin-bottom:14px;font-size:0.88rem;color:#c9d1d9;line-height:1.5">
                <p style="margin:0 0 10px 0">
                    This will run rolling security upgrades across all affected services (Nginx, PHP, MariaDB, OpenSSH, Redis, Samba, etc.) and record cryptographic verification receipts.
                </p>
                <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:8px">
                    <span style="font-weight:600;font-size:0.84rem;color:#e6edf3">Detected Services Requiring Patches:</span>
                    <span id="patchAllTargetsCountBadge" class="pill" style="font-size:0.72rem;padding:2px 8px;background:#3c181a;color:#f85149">0 Pending</span>
                </div>
                <div id="patchAllTargetsList" style="margin-bottom:12px">
                    <!-- Populated dynamically by openPatchAllModal() -->
                </div>
                <div style="background:#090d13;border:1px solid #30363d;border-radius:6px;padding:10px">
                    <ul style="margin:0;padding-left:18px;color:#8b949e;font-size:0.82rem;line-height:1.6">
                        <li>Sequentially upgrades packages with <code>NEEDRESTART_MODE=a</code></li>
                        <li>Enforces runtime security &amp; loopback configuration drop-ins</li>
                        <li>Gracefully reloads modified daemons with zero downtime</li>
                        <li>Generates live progress updates and verified patch receipts</li>
                    </ul>
                </div>
            </div>

            <form method="post" action="/?p=services" id="formPatchAll" class="no-spa">
                <input type="hidden" name="csrf" value="<?= csrf() ?>">
                <input type="hidden" name="action" value="service_patch_all">
                <input type="hidden" name="back" value="services">
                <div style="display:flex;justify-content:flex-end;gap:8px">
                    <button type="button" class="btn" onclick="closePatchAllModal()">Cancel</button>
                    <button type="submit" class="btn-pri" style="background:#238636;border-color:#2ea043">
                        ⚡ Confirm &amp; Patch All Services
                    </button>
                </div>
            </form>
        </div>

        <!-- Phase 2: Live Progress Monitor Dashboard -->
        <div id="patchAllProgressContainer" style="display:none">
            <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:6px">
                <span style="font-weight:600;font-size:0.92rem;color:#e6edf3">Remediation Progress:</span>
                <span id="patchProgressCounter" style="font-weight:700;color:#56d364;font-size:0.9rem">0 / 0 Patched (0%)</span>
            </div>

            <div style="height:8px;background:#21262d;border-radius:4px;overflow:hidden;margin-bottom:12px">
                <div id="patchProgressBar" style="height:100%;width:0%;background:linear-gradient(90deg, #238636, #2ea043);transition:width 0.3s ease"></div>
            </div>

            <div id="patchStatusText" style="padding:10px 12px;background:#090d13;border:1px solid #30363d;border-radius:6px;font-size:0.86rem;color:#c9d1d9;margin-bottom:12px;display:flex;align-items:center;gap:8px">
                <span class="refresh-icon spinning">⏳</span> Initializing patch queue...
            </div>

            <div style="font-size:0.82rem;font-weight:600;color:#8b949e;text-transform:uppercase;letter-spacing:0.5px;margin-bottom:6px">
                Service Patch Queue &amp; Real-time Status:
            </div>
            <div id="patchLiveItemsList" style="display:flex;flex-direction:column;gap:6px;max-height:220px;overflow-y:auto;padding-right:4px;margin-bottom:14px">
                <!-- Live item steps populated dynamically -->
            </div>

            <div id="patchCompleteBox" style="display:none;padding:14px;background:#1b472833;border:1px solid #238636;border-radius:6px;text-align:center">
                <div style="font-size:1.1rem;font-weight:700;color:#56d364;margin-bottom:4px">🛡️ All Services Successfully Patched &amp; Hardened!</div>
                <div id="patchSummaryText" style="font-size:0.86rem;color:#c9d1d9;margin-bottom:12px">All daemons have been updated and verified.</div>
                <div style="display:flex;justify-content:center;gap:8px">
                    <button type="button" class="btn-pri" style="background:#238636;border-color:#2ea043;padding:6px 16px" onclick="closePatchAllModal()">✓ Done</button>
                    <button type="button" class="btn" style="padding:6px 16px" onclick="window.location.reload()">🔄 Refresh Page</button>
                </div>
            </div>
        </div>
    </div>
</div>

<style>
.service-table th {
    padding: 8px 12px;
    font-size: 0.82rem;
    color: #8b949e;
    font-weight: 600;
    text-transform: uppercase;
    letter-spacing: 0.5px;
}
.service-table td {
    padding: 10px 12px;
    border-bottom: 1px solid #21262d;
    vertical-align: middle;
}
.service-table tr:last-child td {
    border-bottom: none;
}
.service-table tr:hover {
    background: #161b2255;
}
.btn-filter {
    background: none;
    border: none;
    color: #8b949e;
    font-size: 0.82rem;
    font-weight: 600;
    padding: 6px 12px;
    border-radius: 6px;
    cursor: pointer;
    transition: all 0.15s ease;
}
.btn-filter:hover {
    color: #e6edf3;
    background: #161b22;
}
.btn-filter.on {
    color: #fff;
    background: #1f6feb;
}
.refresh-icon {
    display: inline-block;
    transition: transform 0.3s ease;
}
.spinning {
    animation: spin 0.8s linear infinite;
}
@keyframes spin {
    from { transform: rotate(0deg); }
    to { transform: rotate(360deg); }
}
.modal-overlay {
    position: fixed;
    top: 0;
    left: 0;
    right: 0;
    bottom: 0;
    background: rgba(0, 0, 0, 0.75);
    backdrop-filter: blur(4px);
    display: flex;
    align-items: center;
    justify-content: center;
    z-index: 9999;
    padding: 20px;
}
.modal-card {
    background: #0d1117;
    border: 1px solid #30363d;
    border-radius: 12px;
    padding: 20px;
    box-shadow: 0 16px 40px rgba(0,0,0,0.8);
}
</style>

<script>
let currentCategoryFilter = 'all';
let currentStatusFilter = 'all';
let currentSearchTerm = '';
let currentJournalUnit = '';
let currentJournalName = '';

function applyServiceFilters() {
    const rows = document.querySelectorAll('.service-row');
    const term = currentSearchTerm.trim().toLowerCase();
    let visibleCount = 0;
    let visibleOurs = 0;
    let visibleSystem = 0;

    rows.forEach(row => {
        const cat = row.getAttribute('data-category') || '';
        const isRun = row.getAttribute('data-running') === '1';
        const isFail = row.getAttribute('data-failed') === '1';
        const unit = row.getAttribute('data-unit') || '';
        const name = row.getAttribute('data-name') || '';
        const desc = row.getAttribute('data-desc') || '';

        // Category filter
        if (currentCategoryFilter !== 'all' && cat !== currentCategoryFilter) {
            row.style.display = 'none';
            return;
        }

        // Status filter
        if (currentStatusFilter === 'running' && !isRun) {
            row.style.display = 'none';
            return;
        }
        if (currentStatusFilter === 'stopped' && isRun) {
            row.style.display = 'none';
            return;
        }
        if (currentStatusFilter === 'failed' && !isFail) {
            row.style.display = 'none';
            return;
        }

        // Search term
        if (term !== '') {
            const matches = unit.toLowerCase().includes(term) ||
                            name.toLowerCase().includes(term) ||
                            desc.toLowerCase().includes(term);
            if (!matches) {
                row.style.display = 'none';
                return;
            }
        }

        row.style.display = '';
        visibleCount++;
        if (cat === 'ours') visibleOurs++;
        else visibleSystem++;
    });

    // Control section container visibility
    const secOurs = document.getElementById('sectionOurs');
    const secSystem = document.getElementById('sectionSystem');
    const emptyMsg = document.getElementById('serviceEmptyMsg');

    if (secOurs) {
        secOurs.style.display = (currentCategoryFilter === 'system' || visibleOurs === 0) ? 'none' : '';
    }
    if (secSystem) {
        secSystem.style.display = (currentCategoryFilter === 'ours' || visibleSystem === 0) ? 'none' : '';
    }
    if (emptyMsg) {
        emptyMsg.style.display = (visibleCount === 0) ? '' : 'none';
    }
}

function setCategoryFilter(cat, btn) {
    currentCategoryFilter = cat;
    document.querySelectorAll('[data-category]').forEach(b => b.classList.remove('on'));
    if (btn) btn.classList.add('on');
    applyServiceFilters();
}

function setStatusFilter(status, btn) {
    currentStatusFilter = status;
    document.querySelectorAll('[data-status]').forEach(b => b.classList.remove('on'));
    if (btn) btn.classList.add('on');
    applyServiceFilters();
}

const searchInput = document.getElementById('serviceSearchInput');
if (searchInput) {
    searchInput.addEventListener('input', (e) => {
        currentSearchTerm = e.target.value;
        const clearBtn = document.getElementById('clearSearchBtn');
        if (clearBtn) {
            clearBtn.style.display = currentSearchTerm ? 'block' : 'none';
        }
        applyServiceFilters();
    });
}

function clearServiceSearch() {
    currentSearchTerm = '';
    const input = document.getElementById('serviceSearchInput');
    if (input) input.value = '';
    const clearBtn = document.getElementById('clearSearchBtn');
    if (clearBtn) clearBtn.style.display = 'none';
    applyServiceFilters();
}

function refreshServicesTelemetry(btn) {
    const icon = btn ? btn.querySelector('.refresh-icon') : null;
    if (icon) icon.classList.add('spinning');

    if (window.wtcSpa && typeof window.wtcSpa.navigateTo === 'function') {
        window.wtcSpa.navigateTo('/?p=services');
        return;
    }

    fetch('/?p=services&spa=1&full=1')
        .then(res => res.text())
        .then(html => {
            const container = document.getElementById('spa-content');
            if (container) {
                container.innerHTML = html;
                const scripts = container.querySelectorAll('script');
                scripts.forEach(oldScript => {
                    const newScript = document.createElement('script');
                    Array.from(oldScript.attributes).forEach(attr => newScript.setAttribute(attr.name, attr.value));
                    newScript.textContent = oldScript.src ? oldScript.textContent
                        : oldScript.textContent.replace(/^(let|const)\s+/gm, 'var ');
                    oldScript.parentNode.replaceChild(newScript, oldScript);
                });
            }
        })
        .catch(err => {
            console.error('Failed to refresh services:', err);
        })
        .finally(() => {
            if (icon) icon.classList.remove('spinning');
        });
}

function showServiceJournalLogs(unit, name) {
    currentJournalUnit = unit;
    currentJournalName = name;

    const modal = document.getElementById('journalModal');
    const title = document.getElementById('journalModalTitle');
    const unitEl = document.getElementById('journalModalUnit');
    const output = document.getElementById('journalOutput');
    const loading = document.getElementById('journalLoading');

    if (modal) modal.style.display = 'flex';
    if (title) title.innerText = '📜 Journal Log: ' + name;
    if (unitEl) unitEl.innerText = unit;
    if (output) {
        output.style.display = 'none';
        output.innerText = '';
    }
    if (loading) loading.style.display = 'block';

    const lines = document.getElementById('journalLineCount') ? document.getElementById('journalLineCount').value : 50;

    fetch('/?action=service_logs&service=' + encodeURIComponent(unit) + '&lines=' + encodeURIComponent(lines))
        .then(res => res.json())
        .then(data => {
            if (loading) loading.style.display = 'none';
            if (output) {
                output.style.display = 'block';
                output.innerText = data.logs || 'No journal log entries found for ' + unit;
            }
        })
        .catch(err => {
            if (loading) loading.style.display = 'none';
            if (output) {
                output.style.display = 'block';
                output.innerText = 'Error fetching journal logs: ' + err.message;
            }
        });
}

function reloadCurrentJournal() {
    if (currentJournalUnit) {
        showServiceJournalLogs(currentJournalUnit, currentJournalName);
    }
}

function copyJournalOutput() {
    const output = document.getElementById('journalOutput');
    if (output && output.innerText) {
        navigator.clipboard.writeText(output.innerText).then(() => {
            alert('Journal logs copied to clipboard!');
        });
    }
}

function closeJournalModal() {
    const modal = document.getElementById('journalModal');
    if (modal) modal.style.display = 'none';
}

const serviceSecData = <?= wtc_js_json($serviceSecurityMap, '{}') ?>;
const serviceAdvisoriesCatalog = <?= wtc_js_json($knownServiceAdvisories, '{}') ?>;
const serviceAuditsMap = <?= wtc_js_json($serviceAuditsMap, '{}') ?>;
const serviceSecIssues = <?= wtc_js_json($secReport['issues'] ?? [], '[]') ?>;

function getUnitAdvisories(unit) {
    const u = unit.toLowerCase();
    const bare = unit.replace(/\.service$/, '');
    if (Array.isArray(serviceAuditsMap[unit])) {
        return serviceAuditsMap[unit];
    }
    if (Array.isArray(serviceAuditsMap[bare])) {
        return serviceAuditsMap[bare];
    }

    const sec = serviceSecData[unit] || serviceSecData[bare];
    let list = [];

    if (sec && sec.has_patch) {
        list.push({
            id: sec.cve || 'USN-Security-Advisory',
            cvss: 7.5,
            severity: 'high',
            epss: 0.0,
            title: 'Security Update Pending: Upgrade to ' + (sec.candidate_version || 'Latest'),
            status: 'pending',
            desc: 'A security advisory has been released for ' + unit + '. Upgrading addresses known stability and security fixes.',
            mitigation: 'Apply 1-click patch in Services Monitor.'
        });
    }

    let catKey = 'system';
    if (u.startsWith('nginx')) catKey = 'nginx';
    else if (u.startsWith('mariadb') || u.startsWith('mysql')) catKey = 'mariadb';
    else if (u.startsWith('php')) catKey = 'php';
    else if (u.startsWith('ssh')) catKey = 'ssh';
    else if (u.startsWith('smbd') || u.startsWith('samba') || u.startsWith('nmbd')) catKey = 'smbd';
    else if (u.startsWith('redis')) catKey = 'redis';
    else if (u.startsWith('vsftpd')) catKey = 'vsftpd';
    else if (u.startsWith('wtc-')) catKey = 'wtc';

    if (serviceAdvisoriesCatalog[catKey]) {
        list = list.concat(serviceAdvisoriesCatalog[catKey]);
    }
    return list;
}

let tooltipHideTimer = null;
function showSecTooltip(el, unit, version, hasPatch) {
    if (tooltipHideTimer) clearTimeout(tooltipHideTimer);
    const tooltip = document.getElementById('secFloatingTooltip');
    if (!tooltip) return;

    const titleEl = document.getElementById('tooltipTitle');
    const badgeEl = document.getElementById('tooltipBadge');
    const verEl = document.getElementById('tooltipVersion');
    const contentEl = document.getElementById('tooltipContent');

    const advisories = getUnitAdvisories(unit);
    const pendingAdvisories = advisories.filter(a => a.status === 'pending' || a.is_affected);
    const u = unit.toLowerCase();
    const isDbPortExposedForUnit = (u.startsWith('mariadb') || u.startsWith('mysql')) && serviceSecIssues.some(iss => iss.id === 'db_port_exposed');

    if (titleEl) titleEl.innerText = unit;
    if (verEl) verEl.innerText = 'Installed: ' + version;

    if (badgeEl) {
        if (isDbPortExposedForUnit) {
            badgeEl.className = 'pill';
            badgeEl.style.background = '#3c181a';
            badgeEl.style.color = '#f85149';
            badgeEl.innerText = '⚠️ LAN Exposed (3306)';
        } else if (pendingAdvisories.length > 0) {
            const topAdv = pendingAdvisories[0];
            badgeEl.className = 'pill';
            badgeEl.style.background = '#3c181a';
            badgeEl.style.color = '#f85149';
            badgeEl.innerText = '⚠️ ' + topAdv.id + (pendingAdvisories.length > 1 ? ` (+${pendingAdvisories.length - 1})` : '');
        } else if (hasPatch) {
            badgeEl.className = 'pill';
            badgeEl.style.background = '#3c181a';
            badgeEl.style.color = '#f85149';
            badgeEl.innerText = '⚠️ Update Pending';
        } else {
            badgeEl.className = 'pill ok';
            badgeEl.style.background = '#1b4728';
            badgeEl.style.color = '#56d364';
            badgeEl.innerText = '🛡️ Patched & Hardened';
        }
    }

    if (contentEl) {
        let html = '';
        if (advisories.length > 0) {
            html += '<div style="font-weight:600;margin-bottom:6px;color:#8b949e">Security Mitigations &amp; Threat Intelligence:</div><ul style="margin:0;padding-left:14px;color:#c9d1d9">';
            advisories.slice(0, 4).forEach(a => {
                const isPending = a.status === 'pending' || a.is_affected;
                const tagColor = isPending ? '#f85149' : '#3fb950';
                const cvssBadge = a.cvss ? ` <span style="font-size:0.7rem;color:#ff7b72">[CVSS ${a.cvss}]</span>` : '';
                html += '<li style="margin-bottom:4px"><b style="color:' + tagColor + '">' + a.id + '</b>' + cvssBadge + ': ' + a.title + '</li>';
            });
            html += '</ul>';
        } else {
            html = '<div style="color:#8b949e">No known active vulnerabilities. Service packages up to date.</div>';
        }
        contentEl.innerHTML = html;
    }

    const rect = el.getBoundingClientRect();
    tooltip.style.display = 'block';

    let left = rect.left;
    if (left + 360 > window.innerWidth) {
        left = window.innerWidth - 370;
    }
    let top = rect.bottom + 8;
    if (top + 200 > window.innerHeight) {
        top = rect.top - tooltip.offsetHeight - 8;
    }
    tooltip.style.left = Math.max(10, left) + 'px';
    tooltip.style.top = Math.max(10, top) + 'px';
}

function hideSecTooltip() {
    tooltipHideTimer = setTimeout(() => {
        const tooltip = document.getElementById('secFloatingTooltip');
        if (tooltip) {
            tooltip.style.display = 'none';
        }
    }, 120);
}

function toggleSecurityDetails() {
    const panel = document.getElementById('securityIssuesPanel');
    if (panel) {
        panel.style.display = panel.style.display === 'none' ? 'block' : 'none';
    }
}

function secEscapeHtml(str) {
    if (str === null || str === undefined) return '';
    return String(str)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#039;');
}

async function checkServiceRowCve(unit, btn) {
    if (!unit) return null;
    const row = document.querySelector('tr.service-row[data-unit="' + unit + '"]');
    const badgeContainer = document.getElementById('sec-badge-' + unit);
    let ver = '';
    if (row) {
        ver = row.getAttribute('data-version') || '';
    }

    const timeEl = document.getElementById('sec-time-' + unit);
    if (btn) {
        btn.disabled = true;
        btn.dataset.origHtml = btn.innerHTML;
        btn.innerHTML = '<span class="refresh-icon spinning">🔍</span> Check';
    }
    if (badgeContainer) {
        badgeContainer.innerHTML = '<span class="pill" style="background:#161b22;color:#8b949e;border:1px solid #30363d">Scanning...</span>';
    }
    if (timeEl) {
        timeEl.innerText = 'Checking feeds...';
        timeEl.style.color = '#e3b341';
    }

    try {
        const url = '/?action=cve_check&unit=' + encodeURIComponent(unit) + '&version=' + encodeURIComponent(ver) + '&force=1';
        const res = await fetch(url);
        const data = await res.json();
        if (data && data.ok) {
            updateRowSecurityUi(unit, data);
            return data;
        } else {
            console.error('CVE check failed for ' + unit, data);
            if (badgeContainer) {
                badgeContainer.innerHTML = '<span class="pill" style="background:#21262d;color:#ff7b72;border:1px solid #da3633">Scan Error</span>';
            }
            if (timeEl) {
                timeEl.innerText = 'Scan failed';
                timeEl.style.color = '#ff7b72';
            }
            return null;
        }
    } catch (err) {
        console.error('CVE check network error for ' + unit, err);
        if (badgeContainer) {
            badgeContainer.innerHTML = '<span class="pill" style="background:#21262d;color:#ff7b72;border:1px solid #da3633">Scan Error</span>';
        }
        if (timeEl) {
            timeEl.innerText = 'Scan error';
            timeEl.style.color = '#ff7b72';
        }
        return null;
    } finally {
        if (btn) {
            btn.disabled = false;
            btn.innerHTML = btn.dataset.origHtml || '🔍 Check';
        }
    }
}

function updateRowSecurityUi(unit, data, skipAdvisories = false) {
    if (!data) return;
    const badgeContainer = document.getElementById('sec-badge-' + unit);
    const row = document.querySelector('tr.service-row[data-unit="' + unit + '"]');
    const timeEl = document.getElementById('sec-time-' + unit);

    if (timeEl) {
        const d = new Date();
        const pad = n => n.toString().padStart(2, '0');
        const fallbackTime = `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
        const timeStr = data.scanned_at || fallbackTime;
        timeEl.innerText = 'Scanned ' + timeStr;
        timeEl.style.color = '#8b949e';
    }

    if (!window.serviceSecData) window.serviceSecData = {};
    if (!window.serviceAuditsMap) window.serviceAuditsMap = {};

    serviceAuditsMap[unit] = data.cves || [];
    const bare = unit.replace(/\.service$/, '');
    serviceAuditsMap[bare] = data.cves || [];

    const hasVulns = !!data.has_vulnerabilities;
    const pendingCves = data.pending_cves || [];
    const primaryCve = data.primary_cve;

    if (hasVulns && primaryCve) {
        serviceSecData[unit] = {
            has_patch: true,
            cve: primaryCve.id,
            candidate_version: primaryCve.fixed_version || 'Latest Security Release',
            installed_version: data.version
        };
        serviceSecData[bare] = serviceSecData[unit];
    } else {
        serviceSecData[unit] = {
            has_patch: false,
            candidate_version: null,
            installed_version: data.version
        };
        serviceSecData[bare] = serviceSecData[unit];
    }

    if (badgeContainer) {
        let badgeHtml = '';
        const safeText = secEscapeHtml(data.badge_text || '🛡️ Hardened');
        const safeUnit = secEscapeHtml(unit);
        const safeVer = secEscapeHtml(data.version || '');
        const patchFlag = hasVulns ? 'true' : 'false';

        if (data.badge_type === 'downgraded') {
            badgeHtml = `<span class="pill" style="background:#490202;color:#ff7b72;border:1px solid #f85149;cursor:pointer;font-weight:bold"
                onmouseenter="showSecTooltip(this, '${safeUnit}', '${safeVer}', ${patchFlag})"
                onmouseleave="hideSecTooltip()"
                onclick="openServicePatchModal('${safeUnit}')">${safeText}</span>`;
        } else if (hasVulns) {
            badgeHtml = `<span class="pill" style="background:#3c181a;color:#f85149;border:1px solid #da3633;cursor:pointer"
                onmouseenter="showSecTooltip(this, '${safeUnit}', '${safeVer}', ${patchFlag})"
                onmouseleave="hideSecTooltip()"
                onclick="openServicePatchModal('${safeUnit}')">${safeText}</span>`;
        } else {
            badgeHtml = `<span class="pill ok" style="background:#1b4728;color:#56d364;border:1px solid #238636;cursor:pointer"
                onmouseenter="showSecTooltip(this, '${safeUnit}', '${safeVer}', ${patchFlag})"
                onmouseleave="hideSecTooltip()"
                onclick="openServicePatchModal('${safeUnit}')">${safeText}</span>`;
        }
        badgeContainer.innerHTML = badgeHtml;
    }

    if (row) {
        row.style.background = hasVulns ? 'rgba(218, 54, 51, 0.08)' : '';
        if (data.version) {
            row.setAttribute('data-version', data.version);
        }
    }

    const verBadge = document.getElementById('ver-badge-' + unit);
    if (verBadge && !hasVulns) {
        verBadge.style.background = '#1b4728';
        verBadge.style.color = '#56d364';
        verBadge.style.borderColor = '#238636';
        const shortVer = (data.version || '').split('-')[0];
        verBadge.innerText = (shortVer ? 'v' + shortVer + ' ' : '') + '🛡️ Hardened';
        verBadge.title = 'Security hardening active \u2022 All CVEs mitigated';
    }

    if (!skipAdvisories) {
        const combinedAdvisories = [
            ...pendingCves,
            ...((data.code_issues || []).map(ci => ({
                id: ci.id || 'CODE-CHECK',
                severity: ci.severity || 'medium',
                title: ci.title || ci.id,
                desc: ci.description || ci.desc || '',
                mitigation: ci.file ? ('Inspect and harden ' + ci.file) : 'Review configuration hardening rules.'
            })))
        ];
        appendSecurityAdvisories(unit, combinedAdvisories, data.version);
        if (data.report && data.report.grade) {
            applyGradeVisuals(data.report.grade, data.report.grade_label, data.report.grade_color);
        }
    }
}

function appendSecurityAdvisories(unit, pendingCves, version, skipMetrics = false) {
    const listEl = document.getElementById('securityIssuesList');
    if (!listEl) return;

    // Remove any previously appended cards for this unit
    const existing = listEl.querySelectorAll(`[data-advisory-unit="${unit}"]`);
    existing.forEach(el => el.remove());

    if (Array.isArray(pendingCves) && pendingCves.length > 0) {
        pendingCves.forEach(adv => {
            const card = document.createElement('div');
            card.className = 'sec-advisory-card';
            card.setAttribute('data-advisory-unit', unit);

            const cvss = parseFloat(adv.cvss) || 0;
            let sev = (adv.severity || '').toLowerCase();
            if (!sev) {
                if (cvss >= 9.0) sev = 'critical';
                else if (cvss >= 7.0) sev = 'high';
                else if (cvss >= 4.0) sev = 'medium';
                else sev = 'low';
            }
            card.setAttribute('data-severity', sev);

            let sevBg = '#161b22', sevColor = '#8b949e', sevBorder = '#30363d';
            if (sev === 'critical') { sevBg = '#490202'; sevColor = '#ff7b72'; sevBorder = '#f85149'; }
            else if (sev === 'high') { sevBg = '#3c181a'; sevColor = '#f85149'; sevBorder = '#da3633'; }
            else if (sev === 'medium') { sevBg = '#2b220d'; sevColor = '#d29922'; sevBorder = '#bb8009'; }
            else if (sev === 'low') { sevBg = '#0c2d6b'; sevColor = '#79c0ff'; sevBorder = '#1f6feb'; }

            const cvssText = adv.cvss ? `[CVSS ${adv.cvss}]` : '';
            const epssText = adv.epss ? ` [EPSS ${(adv.epss * 100).toFixed(1)}%]` : '';
            const title = adv.title || (adv.id + ' Security Vulnerability');
            const desc = adv.desc || adv.details || `Affected range: ${adv.affected_range || 'All unpatched versions'}. Target fixed version: ${adv.fixed_version || 'Latest upstream release'}.`;
            const mitigation = adv.mitigation || `Upgrade ${unit} to current security patch release. Apply 1-click patch in Services Monitor.`;

            card.style.cssText = `background:#090d13;border:1px solid ${sevBorder}66;border-radius:8px;padding:12px;display:flex;justify-content:space-between;align-items:flex-start;flex-wrap:wrap;gap:12px`;
            card.innerHTML = `
                <div style="flex:1;min-width:280px">
                    <div style="display:flex;align-items:center;gap:8px;margin-bottom:4px;flex-wrap:wrap">
                        <span class="pill" style="background:${sevBg};color:${sevColor};border:1px solid ${sevBorder};font-size:0.72rem;padding:2px 8px;font-weight:bold">
                            ${secEscapeHtml(sev.toUpperCase())}
                        </span>
                        <span class="pill" style="background:#21262d;color:#8b949e;font-size:0.7rem;padding:1px 6px">
                            ${secEscapeHtml(unit.toUpperCase())}
                        </span>
                        <b style="font-size:0.92rem;color:#e6edf3">${secEscapeHtml(adv.id)} <span style="font-size:0.75rem;color:#ff7b72">${secEscapeHtml(cvssText)}${secEscapeHtml(epssText)}</span> - ${secEscapeHtml(title)}</b>
                    </div>
                    <p style="margin:4px 0 6px 0;font-size:0.84rem;color:#c9d1d9;line-height:1.4">
                        ${secEscapeHtml(desc)}
                    </p>
                    <div style="font-size:0.8rem;color:#8b949e;display:flex;align-items:center;gap:6px">
                        <span style="color:#58a6ff">💡 Guidance:</span> ${secEscapeHtml(mitigation)}
                    </div>
                </div>
                <div style="white-space:nowrap;align-self:center">
                    <button type="button" class="btn-pri" onclick="openServicePatchModal('${secEscapeHtml(unit)}')" style="background:#238636;border-color:#2ea043;font-size:0.82rem;padding:6px 12px">
                        🛡️ Fix Issue Now
                    </button>
                </div>
            `;
            listEl.prepend(card);
        });
    }

    if (!skipMetrics) {
        recalculateSecurityMetrics();
    }
}

function applyGradeVisuals(grade, gradeLabel, gradeColor, subLabel = 'Grade') {
    const color = gradeColor || '#3fb950';
    const elLetter = document.getElementById('secGradeLetter');
    if (elLetter) {
        elLetter.innerText = grade;
        elLetter.style.color = color;
    }
    const elSub = document.getElementById('secGradeSubLabel');
    if (elSub) {
        elSub.innerText = subLabel;
        elSub.style.color = subLabel === 'Grading' ? color : '#8b949e';
    }
    const elBox = document.getElementById('secGradeBox');
    if (elBox) {
        elBox.style.borderColor = color;
        elBox.style.background = color + '22';
    }
    const elBadge = document.getElementById('secGradeBadge');
    if (elBadge && gradeLabel) {
        elBadge.innerText = gradeLabel;
        elBadge.style.color = color;
        elBadge.style.borderColor = color + '66';
        elBadge.style.background = color + '22';
    }
}

function setSecurityGradingState(isGrading, pctText = '') {
    if (isGrading) {
        const label = pctText ? ('Grading... ' + pctText) : 'Grading...';
        applyGradeVisuals('⏳', label, '#e3b341', 'Grading');
    } else {
        const elSub = document.getElementById('secGradeSubLabel');
        if (elSub) {
            elSub.innerText = 'Grade';
            elSub.style.color = '#8b949e';
        }
    }
}

function recalculateSecurityMetrics() {
    const listEl = document.getElementById('securityIssuesList');
    const cards = listEl ? Array.from(listEl.querySelectorAll('.sec-advisory-card')) : [];

    let totalVulns = cards.length;
    let criticalCount = 0;
    let highCount = 0;
    let mediumCount = 0;
    let lowCount = 0;

    cards.forEach(card => {
        const sev = (card.getAttribute('data-severity') || '').toLowerCase();
        if (sev === 'critical') criticalCount++;
        else if (sev === 'high') highCount++;
        else if (sev === 'medium') mediumCount++;
        else lowCount++;
    });

    const elTotal = document.getElementById('metricTotalVulns');
    if (elTotal) {
        elTotal.innerText = totalVulns;
        elTotal.style.color = totalVulns > 0 ? '#f85149' : '#3fb950';
        if (elTotal.parentElement) {
            elTotal.parentElement.style.borderColor = totalVulns > 0 ? '#da363366' : '#23863644';
        }
    }
    const elCrit = document.getElementById('metricCriticalCves');
    if (elCrit) {
        elCrit.innerText = criticalCount;
        elCrit.style.color = criticalCount > 0 ? '#f85149' : '#8b949e';
        if (elCrit.parentElement) {
            elCrit.parentElement.style.borderColor = criticalCount > 0 ? '#da3633' : '#30363d';
        }
    }
    const elHigh = document.getElementById('metricHighSev');
    if (elHigh) {
        elHigh.innerText = highCount;
        elHigh.style.color = highCount > 0 ? '#ff7b72' : '#8b949e';
        if (elHigh.parentElement) {
            elHigh.parentElement.style.borderColor = highCount > 0 ? '#db6d28' : '#30363d';
        }
    }
    const elMed = document.getElementById('metricMediumSev');
    if (elMed) {
        elMed.innerText = mediumCount;
        elMed.style.color = mediumCount > 0 ? '#e3b341' : '#8b949e';
        if (elMed.parentElement) {
            elMed.parentElement.style.borderColor = mediumCount > 0 ? '#d29922' : '#30363d';
        }
    }

    let grade = 'A+';
    let gradeLabel = 'Excellent';
    let gradeColor = '#3fb950';

    if (criticalCount > 0 || totalVulns >= 100 || highCount >= 25) {
        grade = 'F';
        gradeLabel = 'Critical Risk';
        gradeColor = '#f85149';
    } else if (highCount >= 5 || totalVulns >= 25) {
        grade = 'D';
        gradeLabel = 'High Risk';
        gradeColor = '#ff7b72';
    } else if (highCount > 0 || mediumCount >= 10) {
        grade = 'C';
        gradeLabel = 'Needs Attention';
        gradeColor = '#db6d28';
    } else if (mediumCount > 0 || lowCount >= 5) {
        grade = 'B';
        gradeLabel = 'Fair';
        gradeColor = '#d29922';
    } else if (totalVulns > 0) {
        grade = 'A';
        gradeLabel = 'Good';
        gradeColor = '#58a6ff';
    }

    applyGradeVisuals(grade, gradeLabel, gradeColor, 'Grade');

    const btnToggle = document.getElementById('btnToggleIssues');
    if (btnToggle) {
        if (totalVulns > 0) {
            btnToggle.style.display = 'inline-block';
            btnToggle.innerHTML = `⚠️ View Advisories (${totalVulns})`;
        } else {
            btnToggle.style.display = 'none';
        }
    }

    const noMsg = document.getElementById('noSecurityIssuesMsg');
    const panel = document.getElementById('securityIssuesPanel');
    if (noMsg) noMsg.style.display = totalVulns > 0 ? 'none' : 'block';
    if (listEl) listEl.style.display = totalVulns > 0 ? 'flex' : 'none';
    if (panel && totalVulns > 0 && panel.style.display === 'none') {
        panel.style.display = 'block';
    }

    // Live update patched services telemetry & counter
    const allRows = Array.from(document.querySelectorAll('tr.service-row'));
    const totalUnits = allRows.length;
    let patchedCount = 0;

    allRows.forEach(r => {
        const unit = r.getAttribute('data-unit');
        if (!unit) return;
        const bare = unit.replace(/\.service$/, '');
        const sec = (window.serviceSecData && (window.serviceSecData[unit] || window.serviceSecData[bare])) || null;
        const aud = (window.serviceAuditsMap && (window.serviceAuditsMap[unit] || window.serviceAuditsMap[bare])) || [];

        let hasPending = false;
        if (sec && sec.has_patch) {
            hasPending = true;
        }
        if (!hasPending && Array.isArray(aud)) {
            hasPending = aud.some(a => a.status === 'pending' || a.is_affected);
        }
        const u = unit.toLowerCase();
        if ((u.startsWith('mariadb') || u.startsWith('mysql')) && window.serviceSecIssues && window.serviceSecIssues.some(iss => iss.id === 'db_port_exposed')) {
            hasPending = true;
        }

        const badgeEl = document.getElementById('sec-badge-' + unit);
        if (badgeEl && (badgeEl.innerText.includes('⚠️') || badgeEl.innerText.includes('Vulnerable') || badgeEl.innerText.includes('Update Pending') || badgeEl.innerText.includes('LAN Exposed') || badgeEl.innerText.includes('Failed'))) {
            hasPending = true;
        }

        if (!hasPending) {
            patchedCount++;
        }
    });

    const elPatchedCount = document.getElementById('metricPatchedCount');
    if (elPatchedCount) {
        elPatchedCount.innerHTML = `${patchedCount} <span style="font-size:0.9rem;color:#8b949e;font-weight:400">/ <span id="metricPatchedTotal">${totalUnits}</span></span>`;
    }
    const headerBadge = document.getElementById('headerPatchedBadge');
    if (headerBadge) {
        headerBadge.innerText = `🛡️ ${patchedCount} of ${totalUnits} Patched`;
        if (patchedCount === totalUnits && totalUnits > 0) {
            headerBadge.className = 'pill ok';
            headerBadge.style.background = '#1b4728';
            headerBadge.style.color = '#56d364';
            headerBadge.style.borderColor = '#238636';
        } else {
            headerBadge.className = 'pill';
            headerBadge.style.background = '#3c181a';
            headerBadge.style.color = '#f85149';
            headerBadge.style.borderColor = '#da3633';
        }
    }
}

function applySecurityReportSummary(report) {
    if (!report) return;

    const listEl = document.getElementById('securityIssuesList');
    if (listEl && Array.isArray(report.issues)) {
        listEl.innerHTML = '';
        // Group issues by unit so appendSecurityAdvisories keeps ALL issues per unit without wiping siblings
        const groupedByUnit = {};
        report.issues.forEach(iss => {
            const unitName = iss.unit || iss.category || 'system';
            if (!groupedByUnit[unitName]) groupedByUnit[unitName] = [];
            groupedByUnit[unitName].push({
                id: iss.cve || iss.id,
                severity: iss.severity || 'medium',
                title: iss.title || iss.id,
                desc: iss.desc || iss.description || '',
                mitigation: iss.remediation || 'Review and remediate in Services Monitor.'
            });
        });
        Object.keys(groupedByUnit).forEach(unitName => {
            appendSecurityAdvisories(unitName, groupedByUnit[unitName], '', true);
        });
    }

    if (Array.isArray(report.services)) {
        report.services.forEach(s => {
            if (!s.unit) return;
            const matchingCves = (report.issues || [])
                .filter(iss => iss.unit === s.unit && iss.category === 'package_cve')
                .map(iss => ({
                    id: iss.cve || iss.id,
                    severity: iss.severity || 'high',
                    title: iss.title || iss.id,
                    fixed_version: s.candidate_version || 'Latest security release',
                    is_affected: true,
                    status: 'pending'
                }));
            const matchingCode = (report.issues || [])
                .filter(iss => iss.unit === s.unit && iss.category === 'code_config');
            updateRowSecurityUi(s.unit, {
                ok: true,
                unit: s.unit,
                version: s.installed_version || '',
                has_vulnerabilities: !!s.has_patch || matchingCode.length > 0,
                badge_text: s.has_patch ? ('⚠️ ' + (s.cve || 'Vulnerable') + ((s.cve_count > 1) ? (' (+' + (s.cve_count - 1) + ')') : '')) : (matchingCode.length > 0 ? ('⚠️ Config/Code (' + matchingCode.length + ')') : '🛡️ Patched'),
                badge_type: (s.has_patch || matchingCode.length > 0) ? 'vulnerable' : 'patched',
                primary_cve: matchingCves[0] || (s.has_patch ? { id: s.cve || 'Security Patch', fixed_version: s.candidate_version } : null),
                pending_cves: matchingCves,
                code_issues: matchingCode,
                cves: matchingCves,
                scanned_at: s.last_scanned || ''
            }, true);
        });
    }

    recalculateSecurityMetrics();
    // Apply authoritative backend grade & totals (especially when hundreds of issues exist)
    if (report.grade) {
        applyGradeVisuals(report.grade, report.grade_label, report.grade_color, 'Grade');
    }
    if (typeof report.total_vulnerabilities === 'number') {
        const elTotal = document.getElementById('metricTotalVulns');
        if (elTotal) {
            elTotal.innerText = report.total_vulnerabilities;
            elTotal.style.color = report.total_vulnerabilities > 0 ? '#f85149' : '#3fb950';
        }
        const elCrit = document.getElementById('metricCriticalCves');
        if (elCrit && typeof report.critical_count === 'number') {
            elCrit.innerText = report.critical_count;
            elCrit.style.color = report.critical_count > 0 ? '#f85149' : '#8b949e';
        }
        const elHigh = document.getElementById('metricHighSev');
        if (elHigh && typeof report.high_count === 'number') {
            elHigh.innerText = report.high_count;
            elHigh.style.color = report.high_count > 0 ? '#ff7b72' : '#8b949e';
        }
        const elMed = document.getElementById('metricMediumSev');
        if (elMed && typeof report.medium_count === 'number') {
            elMed.innerText = report.medium_count;
            elMed.style.color = report.medium_count > 0 ? '#e3b341' : '#8b949e';
        }
        const btnToggle = document.getElementById('btnToggleIssues');
        if (btnToggle) {
            btnToggle.style.display = report.total_vulnerabilities > 0 ? 'inline-block' : 'none';
            btnToggle.innerHTML = `⚠️ View Advisories (${report.total_vulnerabilities})`;
        }
    }
}

async function scanVulnerabilities(btn) {
    const rows = Array.from(document.querySelectorAll('tr.service-row'));
    if (!rows || rows.length === 0) return;

    setSecurityGradingState(true);
    if (btn) {
        btn.disabled = true;
        btn.dataset.origHtml = btn.innerHTML;
        btn.innerHTML = '<span class="refresh-icon spinning">🔍</span> Starting worker...';
    }

    let bgCompleted = false;
    try {
        // Trigger background CVE + code vulnerability audit worker (non-blocking)
        const startRes = await fetch('/?action=service_security_scan&async=1&force=1');
        const startData = await startRes.json();
        if (startData && startData.ok) {
            for (let attempt = 0; attempt < 150; attempt++) {
                await new Promise(resolve => setTimeout(resolve, 1200));
                const stRes = await fetch('/?action=cve_scan_status');
                const stData = await stRes.json();
                const pct = stData && stData.status ? (stData.status.percent || 0) : 0;
                const phase = stData && stData.status && stData.status.phase ? stData.status.phase : 'Scanning...';
                setSecurityGradingState(true, pct + '%');
                if (btn) {
                    const shortPhase = phase.length > 28 ? (phase.slice(0, 26) + '...') : phase;
                    btn.innerHTML = `<span class="refresh-icon spinning">🔍</span> ${pct}% · ${secEscapeHtml(shortPhase)}`;
                }
                if (stData && !stData.running) {
                    if (stData.report) {
                        applySecurityReportSummary(stData.report);
                        bgCompleted = true;
                    }
                    break;
                }
            }
        }
    } catch (bgErr) {
        console.warn('Background CVE worker unavailable, falling back to direct scan', bgErr);
    }

    // Fallback: iterate rows safely if background worker could not complete
    if (!bgCompleted) {
        const totalCount = rows.length;
        const CHUNK_SIZE = 2;
        for (let i = 0; i < totalCount; i += CHUNK_SIZE) {
            const batch = rows.slice(i, i + CHUNK_SIZE);
            const inProgress = Math.min(i + batch.length, totalCount);
            const pct = Math.round((inProgress / totalCount) * 100);
            setSecurityGradingState(true, pct + '%');
            if (btn) {
                btn.innerHTML = `<span class="refresh-icon spinning">🔍</span> Scanning (${inProgress}/${totalCount})...`;
            }
            await Promise.all(batch.map(async (row) => {
                const unit = row.getAttribute('data-unit');
                if (!unit) return;
                const rowBtn = document.getElementById('btn-cve-check-' + unit);
                try {
                    await checkServiceRowCve(unit, rowBtn);
                } catch (err) {
                    console.error('Scan error for ' + unit, err);
                }
            }));
            await new Promise(resolve => setTimeout(resolve, 40));
        }
        recalculateSecurityMetrics();
    }

    const lastScanEl = document.getElementById('metricLastScan');
    if (lastScanEl) {
        const d = new Date();
        const pad = n => n.toString().padStart(2, '0');
        lastScanEl.innerText = `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
    }

    if (btn) {
        btn.disabled = false;
        btn.innerHTML = btn.dataset.origHtml || '<span class="refresh-icon">🔍</span> Scan Vulnerabilities';
    }
}

function openServicePatchModal(unit, name) {
    hideSecTooltip();
    const modal = document.getElementById('servicePatchModal');
    const titleEl = document.getElementById('patchModalTitle');
    const unitEl = document.getElementById('patchModalUnit');
    const nameEl = document.getElementById('patchModalUnitName');
    const statusEl = document.getElementById('patchModalStatus');
    const instVerEl = document.getElementById('patchModalInstalledVer');
    const candRow = document.getElementById('patchModalCandidateRow');
    const candVerEl = document.getElementById('patchModalCandidateVer');
    const advContainer = document.getElementById('patchModalAdvisories');
    const submitBtn = document.getElementById('patchModalSubmitBtn');
    const input = document.getElementById('patchFormServiceInput');
    const alertBanner = document.getElementById('patchModalAlertBanner');
    const opDesc = document.getElementById('patchModalOpDesc');

    if (modal) modal.style.display = 'flex';
    const diagBox = document.getElementById('patchModalDiag');
    if (diagBox) {
        diagBox.style.display = 'none';
        diagBox.innerHTML = '';
    }
    if (submitBtn) {
        submitBtn.disabled = false;
    }
    if (titleEl) titleEl.innerText = '🛡️ ' + (name || unit) + ' Vulnerability Audit';
    if (unitEl) unitEl.innerText = unit;
    if (nameEl) nameEl.innerText = (name || unit) + ' (' + unit + ')';
    if (input) input.value = unit;

    const u = unit.toLowerCase();
    const isDbPortExposedForUnit = (u.startsWith('mariadb') || u.startsWith('mysql')) && serviceSecIssues.some(iss => iss.id === 'db_port_exposed');

    if (alertBanner) {
        alertBanner.style.display = isDbPortExposedForUnit ? 'block' : 'none';
    }

    if (opDesc) {
        opDesc.innerText = isDbPortExposedForUnit
            ? 'apt-get upgrade + enforce 127.0.0.1 bind-address in 99-wtc-bind.cnf'
            : 'apt-get install --only-upgrade & reload unit';
    }

    const sec = serviceSecData[unit] || serviceSecData[unit.replace(/\.service$/, '')];
    const installed = (sec && sec.installed_version) ? sec.installed_version : (unit.startsWith('wtc-') ? '1.2.0 (PiLab)' : 'Installed (latest)');
    if (instVerEl) instVerEl.innerText = installed;

    const advisories = getUnitAdvisories(unit);
    const pendingAdvisories = advisories.filter(a => a.status === 'pending' || a.is_affected);
    const hasPatch = (sec && sec.has_patch) || pendingAdvisories.length > 0;

    let targetVerText = '';
    if (pendingAdvisories.length > 0 && pendingAdvisories[0].fixed_version) {
        targetVerText = pendingAdvisories[0].fixed_version;
    } else if (sec && sec.candidate_version) {
        targetVerText = sec.candidate_version;
    }

    if (hasPatch && candRow && candVerEl) {
        candRow.style.display = 'flex';
        candVerEl.innerText = targetVerText || 'Security upgrade available';
    } else if (candRow) {
        candRow.style.display = 'none';
    }

    if (statusEl) {
        if (isDbPortExposedForUnit) {
            statusEl.className = 'pill';
            statusEl.style.background = '#3c181a';
            statusEl.style.color = '#f85149';
            statusEl.innerText = '⚠️ Port 3306 Exposed to LAN';
        } else if (pendingAdvisories.some(a => a.is_downgraded)) {
            statusEl.className = 'pill';
            statusEl.style.background = '#490202';
            statusEl.style.color = '#ff7b72';
            statusEl.innerText = '⚠️ Service Downgrade Detected';
        } else if (pendingAdvisories.length > 0) {
            const topAdv = pendingAdvisories[0];
            const cvssText = topAdv.cvss ? ` (CVSS ${topAdv.cvss} ${(topAdv.severity || '').toUpperCase()})` : '';
            statusEl.className = 'pill';
            statusEl.style.background = '#3c181a';
            statusEl.style.color = '#f85149';
            statusEl.innerText = '⚠️ Vulnerable to ' + topAdv.id + cvssText;
        } else if (sec && sec.has_patch) {
            statusEl.className = 'pill';
            statusEl.style.background = '#3c181a';
            statusEl.style.color = '#f85149';
            statusEl.innerText = '⚠️ Security Update Pending';
        } else {
            statusEl.className = 'pill ok';
            statusEl.style.background = '#1b4728';
            statusEl.style.color = '#56d364';
            statusEl.innerText = '🛡️ All Disclosed CVEs Patched';
        }
    }

    if (submitBtn) {
        if (isDbPortExposedForUnit) {
            submitBtn.innerText = '🛡️ Apply Security Patch & Secure Port 3306';
            submitBtn.style.background = '#238636';
            submitBtn.style.borderColor = '#2ea043';
        } else if (hasPatch) {
            submitBtn.innerText = '🛡️ Apply Security Patch Now';
            submitBtn.style.background = '#238636';
            submitBtn.style.borderColor = '#2ea043';
        } else {
            submitBtn.innerText = '🔄 Re-Verify & Check Updates';
            submitBtn.style.background = '#1f6feb';
            submitBtn.style.borderColor = '#388bfd';
        }
    }

    if (advContainer) {
        if (advisories.length === 0) {
            advContainer.innerHTML = '<div style="padding:10px;background:#161b22;border:1px solid #30363d;border-radius:6px;color:#8b949e">No known active or disclosed vulnerabilities recorded for this daemon.</div>';
        } else {
            let html = '';
            advisories.forEach(a => {
                const isPending = a.status === 'pending' || a.is_affected;
                const borderCol = isPending ? '#da3633' : '#30363d';
                const bgCol = isPending ? '#21090a' : '#0d1117';
                const tagBg = isPending ? '#490202' : '#1b4728';
                const tagColor = isPending ? '#ff7b72' : '#56d364';
                const statusLabel = isPending ? '⚠️ VULNERABLE' : (a.status === 'hardened' ? '🛡️ HARDENED' : '🛡️ PATCHED');
                const cvss = a.cvss || 0;
                const epss = a.epss ? (a.epss * 100).toFixed(1) + '%' : null;

                html += '<div style="background:' + bgCol + ';border:1px solid ' + borderCol + ';border-radius:6px;padding:12px">';
                html += '  <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:6px;flex-wrap:wrap;gap:6px">';
                html += '    <div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">';
                html += '      <b style="color:#e6edf3;font-size:0.9rem">' + a.id + '</b>';
                if (cvss > 0) {
                    const cvssColor = cvss >= 9 ? '#da3633' : (cvss >= 7 ? '#db6d28' : '#388bfd');
                    html += '      <span class="pill" style="font-size:0.68rem;padding:1px 6px;background:' + cvssColor + ';color:#fff;font-weight:700">CVSS ' + cvss.toFixed(1) + ' ' + (a.severity || '').toUpperCase() + '</span>';
                }
                if (epss) {
                    html += '      <span class="pill" style="font-size:0.68rem;padding:1px 6px;background:#5438dc33;color:#d2a8ff;border:1px solid #7c3aed66">EPSS ' + epss + '</span>';
                }
                if (a.cisa_kev) {
                    html += '      <span class="pill" style="font-size:0.68rem;padding:1px 6px;background:#da3633;color:#fff;font-weight:700">CISA KEV</span>';
                }
                html += '    </div>';
                html += '    <div style="display:flex;gap:4px;align-items:center">';
                if (a.id.startsWith('CVE-')) {
                    html += '      <a href="https://www.cve.org/CVERecord?id=' + a.id + '" target="_blank" rel="noopener" class="btn" style="padding:1px 6px;font-size:0.68rem">cve.org ↗</a>';
                    html += '      <a href="https://nvd.nist.gov/vuln/detail/' + a.id + '" target="_blank" rel="noopener" class="btn" style="padding:1px 6px;font-size:0.68rem">NVD ↗</a>';
                    html += '      <a href="https://osv.dev/vulnerability/' + a.id + '" target="_blank" rel="noopener" class="btn" style="padding:1px 6px;font-size:0.68rem">OSV ↗</a>';
                }
                html += '      <span class="pill" style="font-size:0.68rem;padding:2px 8px;background:' + tagBg + ';color:' + tagColor + ';font-weight:700">' + statusLabel + '</span>';
                html += '    </div>';
                html += '  </div>';
                html += '  <div style="font-size:0.86rem;color:#c9d1d9;font-weight:600;margin-bottom:4px">' + a.title + '</div>';
                html += '  <p style="margin:0 0 8px 0;font-size:0.82rem;color:#8b949e;line-height:1.45">' + a.desc + '</p>';

                if (a.affected_ranges && a.affected_ranges.length > 0) {
                    html += '  <div style="background:#090d13;border:1px solid #30363d;border-radius:4px;padding:6px 10px;margin-bottom:6px;font-size:0.78rem">';
                    html += '    <span style="color:#8b949e"><b>Affected Version Ranges:</b> </span>';
                    html += '    <span style="color:#ff7b72;font-family:monospace">';
                    html += a.affected_ranges.map(r => r.display || (r.prefix ? r.prefix + ' < ' + r.before : '< ' + r.before)).join(' &bull; ');
                    html += '    </span>';
                    if (a.fixed_version) {
                        html += '    <div style="color:#7ee787;margin-top:3px"><b>Fixed Target:</b> ' + a.fixed_version + '</div>';
                    }
                    html += '  </div>';
                }

                html += '  <div style="font-size:0.78rem;color:#58a6ff"><span style="color:#7ee787">✓ Mitigation:</span> ' + a.mitigation + '</div>';
                html += '</div>';
            });
            advContainer.innerHTML = html;
        }
    }
}

function closeServicePatchModal() {
    const modal = document.getElementById('servicePatchModal');
    if (modal) modal.style.display = 'none';
}

function getUnitFamilyKey(unit) {
    const u = String(unit || '').toLowerCase().replace(/\.(service|socket|timer|path|target)$/, '');
    if (u.startsWith('php')) return 'php';
    if (u.startsWith('mariadb') || u.startsWith('mysql')) return 'mariadb';
    if (u.startsWith('redis')) return 'redis';
    if (u.startsWith('ssh') || u.startsWith('openssh')) return 'ssh';
    if (u.startsWith('smbd') || u.startsWith('samba') || u.startsWith('nmbd')) return 'smbd';
    if (u.startsWith('nginx')) return 'nginx';
    if (u.startsWith('avahi')) return 'avahi';
    if (u.startsWith('vsftpd')) return 'vsftpd';
    return u;
}

function isAuxiliarySubUnit(unit) {
    const u = String(unit || '').toLowerCase();
    if (u.endsWith('.socket') || u.endsWith('.timer') || u.endsWith('.path') || u.endsWith('.target')) return true;
    if (u.includes('@')) return true;
    if (u.startsWith('phpsessionclean') || u.startsWith('sshd-keygen')) return true;
    return false;
}

function resolvePrimaryFamilyUnit(unit) {
    const fam = getUnitFamilyKey(unit);
    const rows = Array.from(document.querySelectorAll('tr.service-row'));
    const allUnits = rows.map(r => r.getAttribute('data-unit')).filter(Boolean);

    if (fam === 'php') {
        const fpm = allUnits.find(u => u.toLowerCase().includes('fpm') && u.toLowerCase().endsWith('.service'));
        if (fpm) return fpm;
    } else if (fam === 'mariadb') {
        const mdb = allUnits.find(u => u.toLowerCase() === 'mariadb.service') || allUnits.find(u => u.toLowerCase() === 'mysql.service');
        if (mdb) return mdb;
    } else if (fam === 'redis') {
        const rds = allUnits.find(u => u.toLowerCase() === 'redis-server.service') || allUnits.find(u => u.toLowerCase() === 'redis.service');
        if (rds) return rds;
    } else if (fam === 'ssh') {
        const ssh = allUnits.find(u => u.toLowerCase() === 'ssh.service' || u.toLowerCase() === 'sshd.service');
        if (ssh) return ssh;
    } else if (fam === 'avahi') {
        const avh = allUnits.find(u => u.toLowerCase() === 'avahi-daemon.service');
        if (avh) return avh;
    } else if (fam === 'smbd') {
        const smb = allUnits.find(u => u.toLowerCase() === 'smbd.service');
        if (smb) return smb;
    }
    return isAuxiliarySubUnit(unit) ? null : unit;
}

function getUnitsNeedingPatch() {
    const rows = Array.from(document.querySelectorAll('tr.service-row'));
    const targets = [];
    const seenFamilies = new Set();

    rows.forEach(r => {
        const unit = r.getAttribute('data-unit');
        if (!unit) return;
        const bare = unit.replace(/\.service$/, '');
        const sec = (window.serviceSecData && (window.serviceSecData[unit] || window.serviceSecData[bare])) || null;
        const aud = (window.serviceAuditsMap && (window.serviceAuditsMap[unit] || window.serviceAuditsMap[bare])) || [];

        let needsPatch = false;
        if (sec && sec.has_patch) {
            needsPatch = true;
        }
        if (!needsPatch && Array.isArray(aud)) {
            needsPatch = aud.some(a => a.status === 'pending' || a.is_affected);
        }
        const u = unit.toLowerCase();
        if ((u.startsWith('mariadb') || u.startsWith('mysql')) && window.serviceSecIssues && window.serviceSecIssues.some(iss => iss.id === 'db_port_exposed')) {
            needsPatch = true;
        }

        const badgeEl = document.getElementById('sec-badge-' + unit);
        if (badgeEl && (badgeEl.innerText.includes('⚠️') || badgeEl.innerText.includes('Vulnerable') || badgeEl.innerText.includes('Update Pending') || badgeEl.innerText.includes('LAN Exposed'))) {
            needsPatch = true;
        }

        if (needsPatch) {
            const primaryUnit = resolvePrimaryFamilyUnit(unit);
            if (!primaryUnit) return;
            const fam = getUnitFamilyKey(primaryUnit);
            if (!seenFamilies.has(fam)) {
                seenFamilies.add(fam);
                targets.push(primaryUnit);
            }
        }
    });

    // Always place Nginx and PHP-FPM last in the queue so they never restart mid-queue
    targets.sort((a, b) => {
        const rank = u => {
            const fam = getUnitFamilyKey(u);
            if (fam === 'php') return 2;
            if (fam === 'nginx') return 1;
            return 0;
        };
        return rank(a) - rank(b);
    });

    return targets;
}

function setSingleRowBadgeStatus(unit, status, extraData) {
    const badgeContainer = document.getElementById('sec-badge-' + unit);
    const row = document.querySelector('tr.service-row[data-unit="' + unit + '"]');
    const verBadge = document.getElementById('ver-badge-' + unit);
    const timeEl = document.getElementById('sec-time-' + unit);
    const bare = unit.replace(/\.(service|socket|timer|path|target)$/, '');

    if (timeEl) {
        const d = new Date();
        const pad = n => n.toString().padStart(2, '0');
        timeEl.innerText = `Patched ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
        timeEl.style.color = '#56d364';
    }

    if (status === 'patching') {
        if (badgeContainer) {
            badgeContainer.innerHTML = '<span class="pill" style="background:#161b22;color:#e3b341;border:1px solid #bb8009"><span class="refresh-icon spinning">⏳</span> Patching...</span>';
        }
    } else if (status === 'patched') {
        if (badgeContainer) {
            badgeContainer.innerHTML = `<span class="pill ok sec-badge-interactive" style="background:#1b4728;color:#56d364;border:1px solid #238636;font-size:0.75rem;padding:2px 8px;cursor:pointer"
                onmouseenter="showSecTooltip(this, '${secEscapeHtml(unit)}', '', false)"
                onmouseleave="hideSecTooltip()"
                onclick="openServicePatchModal('${secEscapeHtml(unit)}')">🛡️ Patched &amp; Hardened</span>`;
        }
        if (row) {
            row.style.background = '';
            if (extraData && extraData.installed_version) {
                row.setAttribute('data-version', extraData.installed_version);
            }
        }
        if (verBadge) {
            verBadge.style.background = '#1b4728';
            verBadge.style.color = '#56d364';
            verBadge.style.borderColor = '#238636';
            const curVer = (extraData && extraData.installed_version) ? extraData.installed_version : (row ? row.getAttribute('data-version') : '');
            const cleanVer = curVer ? curVer.replace(/^[0-9]+:/, '').split('-')[0] : '';
            const shortVer = cleanVer ? cleanVer.replace(/^([0-9]+\.[0-9]+(?:\.[0-9]+)?(?:p[0-9]+)?).*/, '$1') : '';
            verBadge.innerText = (shortVer ? 'v' + shortVer + ' ' : '') + '🛡️ Hardened';
            verBadge.title = 'Security hardening active \u2022 All CVEs mitigated';
        }
        if (!window.serviceSecData) window.serviceSecData = {};
        window.serviceSecData[unit] = {
            has_patch: false,
            candidate_version: null,
            installed_version: (extraData && extraData.installed_version) || ''
        };
        window.serviceSecData[bare] = window.serviceSecData[unit];

        if (window.serviceAuditsMap) {
            if (Array.isArray(window.serviceAuditsMap[unit])) {
                window.serviceAuditsMap[unit].forEach(a => {
                    a.status = 'hardened';
                    a.patch_applied = true;
                    a.is_affected = false;
                });
            }
            if (Array.isArray(window.serviceAuditsMap[bare])) {
                window.serviceAuditsMap[bare].forEach(a => {
                    a.status = 'hardened';
                    a.patch_applied = true;
                    a.is_affected = false;
                });
            }
        }
    } else if (status === 'failed') {
        if (badgeContainer) {
            badgeContainer.innerHTML = '<span class="pill" style="background:#3c181a;color:#f85149;border:1px solid #da3633">❌ Patch Failed</span>';
        }
    } else if (status === 'unpatched') {
        if (badgeContainer) {
            const verLabel = (extraData && extraData.installed_version) ? extraData.installed_version : 'installed';
            badgeContainer.innerHTML = `<span class="pill" style="background:#3c181a;color:#f85149;border:1px solid #da3633;cursor:pointer"
                onclick="openServicePatchModal('${secEscapeHtml(unit)}')"
                title="Distro apt repo has no newer package than ${secEscapeHtml(verLabel)}">⚠️ Unpatched (${secEscapeHtml(verLabel.split('-')[0])})</span>`;
        }
    }
}

function setRowBadgeStatus(unit, status, extraData) {
    setSingleRowBadgeStatus(unit, status, extraData);
    if (status === 'patched') {
        const fam = getUnitFamilyKey(unit);
        const rows = Array.from(document.querySelectorAll('tr.service-row'));
        rows.forEach(r => {
            const otherUnit = r.getAttribute('data-unit');
            if (otherUnit && otherUnit !== unit && getUnitFamilyKey(otherUnit) === fam) {
                setSingleRowBadgeStatus(otherUnit, 'patched', extraData);
            }
        });
    }
}

function markAdvisoryCardFixed(unit) {
    const fam = getUnitFamilyKey(unit);
    const listEl = document.getElementById('securityIssuesList');
    if (listEl) {
        const cards = Array.from(listEl.querySelectorAll('.sec-advisory-card'));
        cards.forEach(c => {
            const cardUnit = c.getAttribute('data-advisory-unit') || '';
            if (cardUnit === unit || getUnitFamilyKey(cardUnit) === fam) {
                c.remove();
            }
        });
    }
    const bare = unit.replace(/\.service$/, '');
    if (Array.isArray(window.serviceSecIssues)) {
        window.serviceSecIssues = window.serviceSecIssues.filter(iss => {
            const issUnit = iss.unit || '';
            if (issUnit === unit || issUnit === bare || (issUnit && getUnitFamilyKey(issUnit) === fam)) return false;
            if (iss.id === ('patch_' + unit) || iss.id === ('patch_' + bare)) return false;
            if (iss.remediation_id === ('patch_' + unit) || iss.remediation_id === ('patch_' + bare)) return false;
            return true;
        });
        if (fam === 'mariadb') {
            window.serviceSecIssues = window.serviceSecIssues.filter(iss => iss.id !== 'db_port_exposed');
        }
    }
}

function openPatchAllModal() {
    const preInfo = document.getElementById('patchAllPreInfo');
    const progressContainer = document.getElementById('patchAllProgressContainer');
    const completeBox = document.getElementById('patchCompleteBox');

    if (preInfo) preInfo.style.display = 'block';
    if (progressContainer) progressContainer.style.display = 'none';
    if (completeBox) completeBox.style.display = 'none';

    const targets = getUnitsNeedingPatch();
    const badge = document.getElementById('patchAllTargetsCountBadge');
    const list = document.getElementById('patchAllTargetsList');

    if (list) {
        if (targets.length === 0) {
            list.innerHTML = '<div style="color:#8b949e;font-size:0.84rem;padding:4px 0">All service daemons are verified hardened. Running Patch All will perform a full APT dist-upgrade check and verify configuration integrity across all services.</div>';
            if (badge) {
                badge.className = 'pill ok';
                badge.style.background = '#1b4728';
                badge.style.color = '#56d364';
                badge.style.borderColor = '#238636';
                badge.innerText = '0 Pending (All Hardened)';
            }
        } else {
            if (badge) {
                badge.className = 'pill';
                badge.style.background = '#3c181a';
                badge.style.color = '#f85149';
                badge.style.borderColor = '#da3633';
                badge.innerText = targets.length + ' Pending';
            }
            let html = '';
            targets.forEach(u => {
                const advisories = getUnitAdvisories(u);
                const pending = advisories.filter(a => a.status === 'pending' || a.is_affected);
                const reason = pending.length > 0 ? pending[0].id : 'Update Available';
                html += `<div class="pill" style="background:#21262d;color:#c9d1d9;border:1px solid #30363d;font-size:0.78rem;display:flex;align-items:center;gap:6px;padding:3px 8px">
                    <b>${secEscapeHtml(u)}</b>
                    <span style="color:#ff7b72;font-size:0.72rem">[${secEscapeHtml(reason)}]</span>
                </div>`;
            });
            list.innerHTML = html;
        }
    }

    const modal = document.getElementById('patchAllModal');
    if (modal) modal.style.display = 'flex';
}

function closePatchAllModal() {
    const modal = document.getElementById('patchAllModal');
    if (modal) modal.style.display = 'none';
}

function queryLiveCveIntelligence() {
    const input = document.getElementById('cveQueryInput');
    const resultDiv = document.getElementById('cveQueryResult');
    const btn = document.getElementById('btnQueryCve');
    if (!input || !resultDiv) return;
    const cve = input.value.trim();
    if (!cve) {
        alert('Please enter a CVE identifier (e.g. CVE-2024-6387)');
        return;
    }
    if (btn) btn.disabled = true;
    resultDiv.style.display = 'block';
    resultDiv.innerHTML = '<div style="color:#8b949e;display:flex;align-items:center;gap:8px"><span class="refresh-icon spinning">🔍</span> Querying Google OSV, Shodan CVEDB, and FIRST EPSS for ' + cve + '...</div>';

    fetch('/?action=cve_lookup&cve=' + encodeURIComponent(cve))
        .then(r => r.json())
        .then(data => {
            if (!data || !data.ok) {
                resultDiv.innerHTML = '<div style="color:#f85149">⚠️ ' + (data && data.error ? data.error : 'No records found for ' + cve) + '</div>';
                return;
            }
            const cvss = data.cvss || 0;
            const epss = (data.epss ? (data.epss * 100).toFixed(1) + '%' : 'N/A');
            const sevColor = cvss >= 9 ? '#f85149' : (cvss >= 7 ? '#ff7b72' : (cvss >= 4 ? '#e3b341' : '#58a6ff'));
            
            let html = '<div style="display:flex;justify-content:space-between;align-items:center;flex-wrap:wrap;gap:8px;margin-bottom:8px">';
            html += '  <div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap">';
            html += '    <b style="font-size:1.05rem;color:#e6edf3">' + data.cve_id + '</b>';
            html += '    <span class="pill" style="background:' + sevColor + '22;color:' + sevColor + ';border:1px solid ' + sevColor + '66;font-weight:700">CVSS ' + (cvss > 0 ? cvss.toFixed(1) : 'Unscored') + ' ' + (data.severity || '') + '</span>';
            if (data.epss > 0) {
                html += '    <span class="pill" style="background:#5438dc22;color:#d2a8ff;border:1px solid #7c3aed66">EPSS ' + epss + ' Exploit Prob</span>';
            }
            if (data.cisa_kev) {
                html += '    <span class="pill" style="background:#da3633;color:#fff;font-weight:700">⚠️ CISA KEV (Known Exploited)</span>';
            }
            html += '  </div>';
            html += '  <div style="display:flex;gap:6px">';
            html += '    <a href="' + (data.references?.cve_org || 'https://www.cve.org/CVERecord?id=' + data.cve_id) + '" target="_blank" rel="noopener" class="btn" style="font-size:0.74rem;padding:2px 8px">cve.org ↗</a>';
            html += '    <a href="' + (data.references?.nvd || 'https://nvd.nist.gov/vuln/detail/' + data.cve_id) + '" target="_blank" rel="noopener" class="btn" style="font-size:0.74rem;padding:2px 8px">NVD ↗</a>';
            html += '    <a href="' + (data.references?.osv || 'https://osv.dev/vulnerability/' + data.cve_id) + '" target="_blank" rel="noopener" class="btn" style="font-size:0.74rem;padding:2px 8px">OSV.dev ↗</a>';
            html += '  </div>';
            html += '</div>';

            html += '<div style="color:#c9d1d9;font-size:0.86rem;line-height:1.45;margin-bottom:10px">' + data.summary + '</div>';

            if (data.affected_ranges && data.affected_ranges.length > 0) {
                html += '<div style="background:#161b22;border:1px solid #30363d;border-radius:6px;padding:8px 10px;margin-bottom:8px;font-size:0.8rem">';
                html += '  <div style="color:#8b949e;margin-bottom:3px"><b>Affected Version Ranges:</b></div>';
                html += '  <div style="color:#ff7b72;font-family:monospace">';
                data.affected_ranges.forEach(r => {
                    html += '<span style="display:inline-block;margin-right:10px;background:#3c181a;padding:2px 6px;border-radius:3px;margin-bottom:2px">● ' + (r.display || (r.prefix ? r.prefix + ' < ' + r.before : '< ' + r.before)) + '</span>';
                });
                html += '  </div>';
                if (data.fixed_version) {
                    html += '  <div style="color:#7ee787;margin-top:4px"><b>Fixed Version Target:</b> ' + data.fixed_version + '</div>';
                }
                html += '</div>';
            }

            html += '<div style="display:flex;justify-content:space-between;color:#8b949e;font-size:0.74rem;border-top:1px solid #21262d;padding-top:6px;flex-wrap:wrap;gap:6px">';
            html += '  <span><b>Sources:</b> ' + ((data.sources_queried && data.sources_queried.length) ? data.sources_queried.join(', ') : 'Local Threat Catalog') + (data.from_cache ? ' (Cached 24h)' : ' (Live response)') + '</span>';
            html += '  <span><b>Verified:</b> ' + (data.updated_at || new Date().toISOString()) + '</span>';
            html += '</div>';

            resultDiv.innerHTML = html;
        })
        .catch(err => {
            resultDiv.innerHTML = '<div style="color:#f85149">Query error: ' + err.message + '</div>';
        })
        .finally(() => {
            if (btn) btn.disabled = false;
        });
}

function lookupQuickCve(id) {
    const input = document.getElementById('cveQueryInput');
    if (input) {
        input.value = id;
        queryLiveCveIntelligence();
    }
}

// Dynamic AJAX Form Handlers with Progress Indicators
const patchForm = document.getElementById('formServicePatch');
if (patchForm) {
    patchForm.addEventListener('submit', function(e) {
        e.preventDefault();
        e.stopPropagation();
        const submitBtn = document.getElementById('patchModalSubmitBtn');
        const unitInput = document.getElementById('patchFormServiceInput');
        const unit = unitInput ? unitInput.value : '';
        const origText = submitBtn ? submitBtn.innerHTML : '';
        if (submitBtn) {
            submitBtn.disabled = true;
            submitBtn.innerHTML = '⏳ Applying Security Patch & Hardening...';
        }

        const formData = new FormData(patchForm);
        if (!formData.has('csrf')) {
            formData.append('csrf', '<?= h(csrf()) ?>');
        }
        formData.append('is_ajax', '1');

        fetch('/?p=services', {
            method: 'POST',
            body: formData,
            headers: { 'X-Requested-With': 'XMLHttpRequest' }
        })
        .then(async res => {
            const rawText = await res.text();
            try {
                return JSON.parse(rawText);
            } catch (parseErr) {
                const match = rawText.match(/\{[\s\S]*\}/);
                if (match) return JSON.parse(match[0]);
                throw new Error(rawText || 'Invalid JSON response');
            }
        })
        .then(data => {
            if (data && data.ok) {
                if (data.report && typeof applySecurityReportSummary === 'function') {
                    applySecurityReportSummary(data.report);
                }
                const unitSvc = data.report && Array.isArray(data.report.services)
                    ? data.report.services.find(s => s.unit === unit)
                    : null;
                const stillHasPatch = unitSvc ? !!unitSvc.has_patch : false;

                if (submitBtn) {
                    if (data.upgraded) {
                        submitBtn.innerHTML = '🛡️ Upgraded on SD Card (' + secEscapeHtml(data.installed_version || '') + ')';
                        submitBtn.style.background = '#238636';
                    } else if (!stillHasPatch) {
                        submitBtn.innerHTML = '🛡️ Hardened & Patched!';
                        submitBtn.style.background = '#238636';
                    } else {
                        submitBtn.innerHTML = 'ℹ️ Repo at Latest (' + secEscapeHtml(data.installed_version || '') + ')';
                        submitBtn.style.background = '#bb8009';
                    }
                }
                if (unit) {
                    if (!stillHasPatch) {
                        setRowBadgeStatus(unit, 'patched', data);
                        markAdvisoryCardFixed(unit);
                    } else {
                        setRowBadgeStatus(unit, 'unpatched', data);
                    }
                    recalculateSecurityMetrics();
                }
                if (stillHasPatch && !data.upgraded) {
                    const msgBox = document.getElementById('patchModalStatus');
                    const diagBox = document.getElementById('patchModalDiag');
                    let diagMsg = '';
                    if (data.overlay_root) {
                        diagMsg = '⚠️ <b>OverlayFS Read-Only Root:</b> Root filesystem is mounted as OverlayFS/RAM — SD card package changes will not persist across reboots.';
                        if (msgBox) msgBox.innerText = '⚠️ OverlayFS RO Root';
                    } else if (data.upstream_error || data.apt_error) {
                        const errDetail = [data.apt_error, data.upstream_error].filter(Boolean).join(' | ');
                        diagMsg = '⚠️ <b>Package Upgrade Blocked on Pi:</b> ' + secEscapeHtml(errDetail);
                        if (msgBox) msgBox.innerText = '⚠️ Upgrade Blocked';
                    } else {
                        diagMsg = '⚠️ <b>No Newer Package Installed:</b> Installed version remains <code>' + secEscapeHtml(data.installed_version || 'installed') + '</code>. Check <code>sudo wtc-manage --patch-diagnose</code> on the Pi.';
                        if (msgBox) msgBox.innerText = '⚠️ Apt at Latest (' + (data.installed_version || 'installed') + ')';
                    }
                    if (diagBox) {
                        diagBox.innerHTML = diagMsg + '<div style="margin-top:8px"><button type="button" class="btn" style="padding:3px 10px;font-size:0.76rem" onclick="window.location.reload()">🔄 Refresh Page</button></div>';
                        diagBox.style.display = 'block';
                    }
                    if (submitBtn) {
                        submitBtn.disabled = false;
                    }
                } else {
                    const famKey = getUnitFamilyKey(unit);
                    const reloadDelay = (famKey === 'nginx' || famKey === 'php') ? 3200 : 900;
                    setTimeout(() => {
                        closeServicePatchModal();
                        window.location.reload();
                    }, reloadDelay);
                }
            } else {
                alert('Patch failed: ' + (data && data.error ? data.error : 'Unknown error'));
                if (submitBtn) {
                    submitBtn.disabled = false;
                    submitBtn.innerHTML = origText;
                }
            }
        })
        .catch(err => {
            console.error('AJAX patch error, falling back to form submit:', err);
            patchForm.submit();
        });
    });
}

const patchAllForm = document.getElementById('formPatchAll');
if (patchAllForm) {
    patchAllForm.addEventListener('submit', async function(e) {
        e.preventDefault();
        e.stopPropagation();
        if (patchAllForm.dataset.running === '1') return;
        patchAllForm.dataset.running = '1';
        try {

        const csrfInput = patchAllForm.querySelector('input[name="csrf"]');
        const csrfToken = (csrfInput && csrfInput.value) ? csrfInput.value : '<?= h(csrf()) ?>';

        const preInfo = document.getElementById('patchAllPreInfo');
        const progressContainer = document.getElementById('patchAllProgressContainer');
        const progressBar = document.getElementById('patchProgressBar');
        const progressCounter = document.getElementById('patchProgressCounter');
        const statusText = document.getElementById('patchStatusText');
        const liveItemsList = document.getElementById('patchLiveItemsList');
        const completeBox = document.getElementById('patchCompleteBox');

        if (preInfo) preInfo.style.display = 'none';
        if (progressContainer) progressContainer.style.display = 'block';
        if (completeBox) completeBox.style.display = 'none';

        let targets = getUnitsNeedingPatch();
        if (targets.length === 0) {
            const rows = Array.from(document.querySelectorAll('tr.service-row'));
            const seenFamilies = new Set();
            rows.forEach(r => {
                const u = r.getAttribute('data-unit');
                if (!u) return;
                const primaryUnit = resolvePrimaryFamilyUnit(u);
                if (!primaryUnit) return;
                const fam = getUnitFamilyKey(primaryUnit);
                if (!seenFamilies.has(fam)) {
                    seenFamilies.add(fam);
                    targets.push(primaryUnit);
                }
            });
            targets.sort((a, b) => {
                const rank = u => {
                    const fam = getUnitFamilyKey(u);
                    if (fam === 'php') return 2;
                    if (fam === 'nginx') return 1;
                    return 0;
                };
                return rank(a) - rank(b);
            });
        }

        const totalTargets = targets.length;
        if (liveItemsList) {
            liveItemsList.innerHTML = '';
            targets.forEach(u => {
                const row = document.querySelector('tr.service-row[data-unit="' + u + '"]');
                const displayName = row ? (row.getAttribute('data-name') || u) : u;
                const div = document.createElement('div');
                div.id = 'patchLiveItem-' + u;
                div.style.cssText = 'display:flex;justify-content:space-between;align-items:center;background:#090d13;padding:8px 12px;border-radius:6px;border:1px solid #30363d;transition:all 0.2s ease';
                div.innerHTML = `
                    <div style="display:flex;align-items:center;gap:8px">
                        <span id="patchLiveIcon-${secEscapeHtml(u)}">⚪</span>
                        <div style="display:flex;flex-direction:column">
                            <b style="color:#e6edf3;font-size:0.86rem">${secEscapeHtml(displayName)}</b>
                            <code style="font-size:0.74rem;color:#79c0ff">${secEscapeHtml(u)}</code>
                        </div>
                    </div>
                    <span id="patchLiveBadge-${secEscapeHtml(u)}" class="pill" style="background:#21262d;color:#8b949e;font-size:0.75rem;padding:2px 8px">Queued</span>
                `;
                liveItemsList.appendChild(div);
            });
        }

        let patchedSuccessCount = 0;

        for (let i = 0; i < totalTargets; i++) {
            const unit = targets[i];
            const liveIcon = document.getElementById('patchLiveIcon-' + unit);
            const liveBadge = document.getElementById('patchLiveBadge-' + unit);
            const liveItem = document.getElementById('patchLiveItem-' + unit);

            if (liveIcon) liveIcon.innerHTML = '<span class="refresh-icon spinning">⏳</span>';
            if (liveBadge) {
                liveBadge.style.background = '#1f6feb';
                liveBadge.style.color = '#fff';
                liveBadge.style.borderColor = '#388bfd';
                liveBadge.innerText = 'Patching...';
            }
            if (liveItem) {
                liveItem.style.borderColor = '#1f6feb';
                liveItem.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
            }

            if (statusText) {
                statusText.innerHTML = '<span class="refresh-icon spinning">⏳</span> Applying security patch and configuration hardening for <b>' + secEscapeHtml(unit) + '</b> (' + (i + 1) + '/' + totalTargets + ')...';
            }

            setRowBadgeStatus(unit, 'patching');

            const formData = new FormData();
            formData.append('csrf', csrfToken);
            formData.append('action', 'service_patch');
            formData.append('service', unit);
            formData.append('is_ajax', '1');

            try {
                const res = await fetch('/?p=services', {
                    method: 'POST',
                    body: formData,
                    headers: { 'X-Requested-With': 'XMLHttpRequest' }
                });
                const rawText = await res.text();
                let data = null;
                try {
                    data = JSON.parse(rawText);
                } catch (parseErr) {
                    const match = rawText.match(/\{[\s\S]*\}/);
                    if (match) data = JSON.parse(match[0]);
                }

                if (data && data.ok) {
                    if (data.report && typeof applySecurityReportSummary === 'function') {
                        applySecurityReportSummary(data.report);
                    }
                    const unitSvc = data.report && Array.isArray(data.report.services)
                        ? data.report.services.find(s => s.unit === unit)
                        : null;
                    const stillHasPatch = unitSvc ? !!unitSvc.has_patch : false;

                    if (liveIcon) liveIcon.innerText = stillHasPatch ? '⚠️' : '✅';
                    if (liveBadge) {
                        if (!stillHasPatch) {
                            liveBadge.style.background = '#1b4728';
                            liveBadge.style.color = '#56d364';
                            liveBadge.style.borderColor = '#238636';
                            liveBadge.innerText = data.upgraded ? ('🛡️ Upgraded ' + (data.installed_version || '')) : '🛡️ Hardened';
                            setRowBadgeStatus(unit, 'patched', data);
                            markAdvisoryCardFixed(unit);
                        } else {
                            liveBadge.style.background = '#2b220d';
                            liveBadge.style.color = '#e3b341';
                            liveBadge.style.borderColor = '#bb8009';
                            if (data.overlay_root) {
                                liveBadge.innerText = '⚠️ OverlayFS RO Root';
                                liveBadge.title = 'Root filesystem is OverlayFS (RAM) — changes do not persist across reboots';
                            } else if (data.upstream_error || data.apt_error) {
                                const errDetail = [data.apt_error, data.upstream_error].filter(Boolean).join(' | ');
                                liveBadge.innerText = '⚠️ Upgrade Blocked (' + (data.installed_version || '') + ')';
                                liveBadge.title = errDetail;
                                if (liveItem) {
                                    const errLine = document.createElement('div');
                                    errLine.style.cssText = 'font-size:0.72rem;color:#e3b341;margin-top:4px;word-break:break-word;width:100%';
                                    errLine.textContent = errDetail;
                                    liveItem.style.flexWrap = 'wrap';
                                    liveItem.appendChild(errLine);
                                }
                            } else {
                                liveBadge.innerText = '⚠️ Apt at Latest (' + (data.installed_version || '') + ')';
                            }
                            setRowBadgeStatus(unit, 'unpatched', data);
                        }
                    }
                    if (liveItem) liveItem.style.borderColor = stillHasPatch ? '#bb800966' : '#23863666';
                    if (!stillHasPatch) patchedSuccessCount++;
                } else {
                    if (liveIcon) liveIcon.innerText = '❌';
                    if (liveBadge) {
                        liveBadge.style.background = '#3c181a';
                        liveBadge.style.color = '#f85149';
                        liveBadge.style.borderColor = '#da3633';
                        liveBadge.innerText = 'Failed';
                        if (data && data.error) liveBadge.title = data.error;
                    }
                    if (liveItem) liveItem.style.borderColor = '#da363366';
                    setRowBadgeStatus(unit, 'failed');
                }
            } catch (err) {
                console.error('Error patching unit ' + unit, err);
                if (liveIcon) liveIcon.innerText = '❌';
                if (liveBadge) {
                    liveBadge.style.background = '#3c181a';
                    liveBadge.style.color = '#f85149';
                    liveBadge.innerText = 'Network Error';
                }
                setRowBadgeStatus(unit, 'failed');
            }

            const pct = Math.round(((i + 1) / totalTargets) * 100);
            if (progressBar) progressBar.style.width = pct + '%';
            if (progressCounter) {
                progressCounter.innerText = `${patchedSuccessCount} / ${totalTargets} Patched (${pct}%)`;
            }

            recalculateSecurityMetrics();
            const famKey = getUnitFamilyKey(unit);
            const waitMs = (famKey === 'nginx' || famKey === 'php') ? 3200 : 80;
            await new Promise(r => setTimeout(r, waitMs));
        }

        // Run final system-wide dist-upgrade & global configuration hardening sync
        if (statusText) {
            statusText.innerHTML = '<span class="refresh-icon spinning">⏳</span> Finalizing OS dist-upgrade, security receipts &amp; service verification...';
        }

        const allForm = new FormData();
        allForm.append('csrf', csrfToken);
        allForm.append('action', 'service_patch_all');
        allForm.append('is_ajax', '1');

        try {
            const allRes = await fetch('/?p=services', {
                method: 'POST',
                body: allForm,
                headers: { 'X-Requested-With': 'XMLHttpRequest' }
            });
            const allText = await allRes.text();
            let allData = null;
            try {
                allData = JSON.parse(allText);
            } catch (e) {
                const m = allText.match(/\{[\s\S]*\}/);
                if (m) allData = JSON.parse(m[0]);
            }
            if (allData && allData.ok) {
                if (allData.report && typeof applySecurityReportSummary === 'function') {
                    applySecurityReportSummary(allData.report);
                } else {
                    const rows = Array.from(document.querySelectorAll('tr.service-row'));
                    rows.forEach(r => {
                        const u = r.getAttribute('data-unit');
                        if (u) {
                            setSingleRowBadgeStatus(u, 'patched');
                            markAdvisoryCardFixed(u);
                        }
                    });
                }
            }
        } catch (e) {
            console.warn('Final dist-upgrade verify warning:', e);
        }

        if (progressBar) progressBar.style.width = '100%';
        if (progressCounter) {
            progressCounter.innerText = `${patchedSuccessCount} / ${totalTargets} Patched (100%)`;
        }
        const allPatched = patchedSuccessCount === totalTargets && totalTargets > 0;
        if (statusText) {
            if (allPatched) {
                statusText.innerHTML = '🛡️ <b>Remediation Complete:</b> All services successfully patched and verified hardened.';
                statusText.style.borderColor = '#238636';
            } else {
                statusText.innerHTML = `⚠️ <b>Remediation Finished:</b> ${patchedSuccessCount} of ${totalTargets} services resolved cleanly; remaining items reflect upstream distro limits or errors.`;
                statusText.style.borderColor = '#bb8009';
            }
        }
        if (completeBox) {
            completeBox.style.display = 'block';
        }
        const sumText = document.getElementById('patchSummaryText');
        if (sumText) {
            sumText.innerText = allPatched
                ? `Successfully patched ${patchedSuccessCount} of ${totalTargets} services on the SD card. All system services are running hardened configurations.`
                : `Completed ${patchedSuccessCount} of ${totalTargets} services cleanly on the SD card. Remaining services are already at the newest available apt release or reported errors above.`;
        }
        recalculateSecurityMetrics();
        } finally {
            patchAllForm.dataset.running = '0';
        }
    });
}

function upgradeServiceToLatest(unit, name, btn) {
    if (!unit) return;
    const label = name || unit;
    if (!confirm('Upgrade ' + label + ' (' + unit + ') to the latest available version?')) {
        return;
    }

    const rowBtn = document.getElementById('btn-upgrade-' + unit);
    const activeBtn = btn || rowBtn;
    const origHtml = activeBtn ? activeBtn.innerHTML : '';
    const origRowHtml = rowBtn ? rowBtn.innerHTML : '';

    if (activeBtn) {
        activeBtn.disabled = true;
        activeBtn.innerHTML = '<span class="refresh-icon spinning">⏳</span> Upgrading...';
    }
    if (rowBtn && rowBtn !== activeBtn) {
        rowBtn.disabled = true;
        rowBtn.innerHTML = '<span class="refresh-icon spinning">⏳</span> Upgrading...';
    }

    const formData = new FormData();
    formData.append('csrf', '<?= h(csrf()) ?>');
    formData.append('action', 'service_upgrade');
    formData.append('service', unit);
    formData.append('is_ajax', '1');

    fetch('/?p=services', {
        method: 'POST',
        body: formData,
        headers: { 'X-Requested-With': 'XMLHttpRequest' }
    })
    .then(async res => {
        const rawText = await res.text();
        try {
            return JSON.parse(rawText);
        } catch (parseErr) {
            const match = rawText.match(/\{[\s\S]*\}/);
            if (match) return JSON.parse(match[0]);
            throw new Error(rawText || 'Invalid JSON response');
        }
    })
    .then(data => {
        if (data && data.ok) {
            if (data.report && typeof applySecurityReportSummary === 'function') {
                applySecurityReportSummary(data.report);
            }
            const unitSvc = data.report && Array.isArray(data.report.services)
                ? data.report.services.find(s => s.unit === unit)
                : null;
            const stillHasPatch = unitSvc ? !!unitSvc.has_patch : false;

            if (!stillHasPatch) {
                setRowBadgeStatus(unit, 'patched', data);
                markAdvisoryCardFixed(unit);
            } else {
                setRowBadgeStatus(unit, 'unpatched', data);
            }
            recalculateSecurityMetrics();

            const verTag = data.installed_version ? (' (' + secEscapeHtml(data.installed_version.split('-')[0]) + ')') : '';
            const errDetail = [data.apt_error, data.upstream_error].filter(Boolean).join(' | ');
            if (!data.upgraded && errDetail) {
                if (activeBtn) { activeBtn.innerHTML = '⚠️ Blocked'; activeBtn.title = errDetail; }
                if (rowBtn && rowBtn !== activeBtn) { rowBtn.innerHTML = '⚠️ Blocked'; rowBtn.title = errDetail; }
                alert('Upgrade did not install a newer version for ' + unit + ':\n' + errDetail);
            } else {
                const doneText = data.upgraded ? ('✅ Upgraded' + verTag) : ('✅ Latest' + verTag);
                if (activeBtn) activeBtn.innerHTML = doneText;
                if (rowBtn && rowBtn !== activeBtn) rowBtn.innerHTML = doneText;
            }

            const famKey = getUnitFamilyKey(unit);
            if (data.upgraded || famKey === 'nginx' || famKey === 'php') {
                const reloadDelay = (famKey === 'nginx' || famKey === 'php') ? 3200 : 1200;
                setTimeout(() => {
                    window.location.reload();
                }, reloadDelay);
            } else {
                setTimeout(() => {
                    if (activeBtn) { activeBtn.disabled = false; activeBtn.innerHTML = origHtml; }
                    if (rowBtn && rowBtn !== activeBtn) { rowBtn.disabled = false; rowBtn.innerHTML = origRowHtml; }
                }, 2500);
            }
        } else {
            const errMsg = (data && data.error) ? data.error : 'Unknown error';
            alert('Upgrade failed for ' + unit + ': ' + errMsg);
            if (activeBtn) { activeBtn.disabled = false; activeBtn.innerHTML = origHtml; }
            if (rowBtn && rowBtn !== activeBtn) { rowBtn.disabled = false; rowBtn.innerHTML = origRowHtml; }
        }
    })
    .catch(err => {
        console.error('Service upgrade error:', err);
        alert('Upgrade request failed for ' + unit + ': ' + (err.message || 'Network error'));
        if (activeBtn) { activeBtn.disabled = false; activeBtn.innerHTML = origHtml; }
        if (rowBtn && rowBtn !== activeBtn) { rowBtn.disabled = false; rowBtn.innerHTML = origRowHtml; }
    });
}

/* ===================== Version selection (upgrade / downgrade / pin) ===================== */
window._svcVer = { unit: '', name: '', data: null, busy: false };

function svcVerParse(res) {
    return res.text().then(raw => {
        try { return JSON.parse(raw); } catch (e) {
            const m = raw.match(/\{[\s\S]*\}/);
            if (m) return JSON.parse(m[0]);
            throw new Error(raw || 'Invalid JSON response');
        }
    });
}

function svcVerEnsureModal() {
    let m = document.getElementById('serviceVersionsModal');
    if (m) return m;
    m = document.createElement('div');
    m.id = 'serviceVersionsModal';
    m.style.cssText = 'display:none;position:fixed;inset:0;background:rgba(1,4,9,0.82);z-index:10000;align-items:center;justify-content:center';
    m.innerHTML = '<div style="background:#0d1117;border:1px solid #30363d;border-radius:12px;width:min(880px,95vw);max-height:88vh;overflow:auto;padding:18px;box-shadow:0 12px 40px rgba(0,0,0,.6)">' +
        '<div style="display:flex;justify-content:space-between;align-items:flex-start;margin-bottom:12px">' +
        '<div><h3 style="margin:0;font-size:1.1rem">🔀 Service Versions</h3><code id="svcVerUnit" style="font-size:0.8rem;color:#79c0ff"></code></div>' +
        '<button type="button" class="btn" style="padding:4px 10px;font-size:0.8rem" onclick="closeServiceVersionsModal()">✕ Close</button></div>' +
        '<div id="svcVerBody" style="font-size:0.86rem;color:#c9d1d9"></div></div>';
    m.addEventListener('click', e => { if (e.target === m) closeServiceVersionsModal(); });
    document.body.appendChild(m);
    return m;
}

function closeServiceVersionsModal() {
    const m = document.getElementById('serviceVersionsModal');
    if (m) m.style.display = 'none';
}

function openServiceVersionsModal(unit, name) {
    const m = svcVerEnsureModal();
    window._svcVer.unit = unit;
    window._svcVer.name = name || unit;
    document.getElementById('svcVerUnit').innerText = (name || unit) + ' (' + unit + ')';
    m.style.display = 'flex';
    svcVerLoad();
}

function svcVerLoad(keepResult, cb) {
    const body = document.getElementById('svcVerBody');
    if (!keepResult) body.innerHTML = '<div style="padding:20px;color:#8b949e">⏳ Loading available versions (apt)…</div>';
    fetch('/?action=service_versions&service=' + encodeURIComponent(window._svcVer.unit))
        .then(svcVerParse)
        .then(data => {
            window._svcVer.data = data;
            svcVerRender(keepResult);
            if (typeof cb === 'function') cb();
        })
        .catch(err => {
            body.innerHTML = '<div style="color:#f85149;padding:12px">Could not load versions: ' + secEscapeHtml(err.message || String(err)) + '</div>';
        });
}

function svcVerShort(v) {
    return String(v || '').replace(/^[0-9]+:/, '').split('-')[0] || String(v || '');
}

function svcVerRender(keepResult) {
    const d = window._svcVer.data;
    const body = document.getElementById('svcVerBody');
    const resultEl = document.getElementById('svcVerResult');
    const savedResult = (keepResult && resultEl) ? resultEl.innerHTML : '';
    if (!d || !d.ok) {
        body.innerHTML = '<div style="color:#f85149;padding:12px">' + secEscapeHtml((d && d.error) || 'Unable to read versions') + '</div>';
        return;
    }
    const e = secEscapeHtml;
    let h = '';
    h += '<div style="background:#090d13;border:1px solid #30363d;border-radius:8px;padding:12px;margin-bottom:12px">';
    h += '<div style="display:flex;justify-content:space-between;gap:8px;flex-wrap:wrap"><span>Active version <b style="color:#e6edf3">(only one runs at a time)</b></span>';
    h += '<span><code style="color:#79c0ff">' + e(d.package) + ' ' + e(d.installed_version) + '</code>';
    if (d.pinned) h += ' <span class="pill" style="background:#2a1b3d;color:#d2a8ff;border:1px solid #a371f766">📌 pinned</span>';
    h += '</span></div>';
    h += '<div style="margin-top:8px;font-size:0.78rem;color:#8b949e">Packages are installed on the SD card; the service is then restarted so it loads from the SD card.';
    if (d.overlay_root) h += ' <span style="color:#d29922">⚠️ Root filesystem is ' + e(d.root_fs) + ' - make sure the SD card is writable so the change persists.</span>';
    h += '</div>';
    if (d.pinned) {
        h += '<div style="margin-top:8px;display:flex;gap:8px;align-items:center;flex-wrap:wrap"><span style="font-size:0.78rem;color:#8b949e">Pinned versions are skipped by Patch All and updates.</span>';
        h += '<button type="button" class="btn" style="padding:3px 8px;font-size:0.75rem" onclick="svcVerUnpin()">Unpin (follow updates)</button></div>';
    }
    h += '</div>';

    const vr = d.vendor_repo || {};
    const ageS = d.lists_age_seconds;
    const ageTxt = (ageS === null || ageS === undefined) ? 'unknown' :
        (ageS < 3600 ? Math.round(ageS / 60) + ' min ago' : (ageS < 172800 ? Math.round(ageS / 3600) + ' h ago' : Math.round(ageS / 86400) + ' days ago'));
    h += '<div style="background:#10161f;border:1px solid #388bfd66;border-radius:8px;padding:10px 12px;margin-bottom:12px">';
    if (vr.name) {
        if (vr.enabled) {
            h += '<div style="margin-bottom:6px">📦 Vendor repository <b>' + e(vr.name) + '</b> is <span style="color:#3fb950">enabled</span>.</div>';
        } else {
            h += '<div style="margin-bottom:6px">📦 Newer and older releases (including other series) come from <b>' + e(vr.name) + '</b> (' + e(vr.url) + '). This adds a signed third-party APT repository to the system.</div>';
            h += '<button type="button" class="btn" style="padding:3px 10px;font-size:0.78rem;border-color:#388bfd66;color:#58a6ff;margin-right:6px" onclick="svcVerEnableRepo()">➕ Add repository…</button>';
        }
    }
    h += '<button type="button" class="btn" style="padding:3px 10px;font-size:0.78rem" onclick="svcVerRefresh()">🔄 Refresh package lists</button>';
    h += ' <span style="font-size:0.75rem;color:#8b949e">Lists updated: ' + e(ageTxt) + '</span>';
    if (d.family === 'php' && (d.known_series || []).length) {
        h += '<div style="margin-top:6px;font-size:0.76rem;color:#8b949e">PHP series known to apt: ' + e(d.known_series.join(', ')) + '. A series that is not listed is not published for this OS release by the configured repositories.</div>';
    }
    h += '</div>';

    h += '<div style="font-weight:600;margin:6px 0">Available versions</div>';
    const list = d.versions || [];
    if (!list.length) {
        h += '<div style="color:#8b949e;padding:8px">No installable versions found. Run an apt update or add the vendor repository above.</div>';
    } else {
        h += '<div style="border:1px solid #30363d;border-radius:8px;overflow:hidden;margin-bottom:12px"><table style="width:100%;border-collapse:collapse;font-size:0.82rem">';
        list.forEach((r, i) => {
            const cur = !!r.installed;
            let tag = '';
            if (cur) tag += '<span class="pill" style="background:#12261e;color:#3fb950;border:1px solid #2ea04366">● active</span> ';
            if (r.direction === 'newer') tag += '<span class="pill" style="background:#10201a;color:#7ee787;border:1px solid #2ea04344">⬆️ newer</span> ';
            if (r.direction === 'older') tag += '<span class="pill" style="background:#2b1d0e;color:#f2cc60;border:1px solid #d2992244">⬇️ older</span> ';
            if (r.candidate) tag += '<span class="pill" style="background:#161b22;color:#79c0ff;border:1px solid #30363d">candidate</span> ';
            if (r.built_locally) {
                tag += '<span class="pill" style="background:#12261e;color:#7ee787;border:1px solid #2ea04366" title="Already compiled and installed in /opt/wtc-custom">📦 built</span> ';
            }
            if (r.source_type === 'source') {
                if (!r.built_locally) tag += '<span class="pill" style="background:#1c1726;color:#d2a8ff;border:1px solid #a371f766" title="No APT release candidate for this version; build from raw source">no APT candidate</span> ';
            } else if (r.apt_installable === false) {
                tag += '<span class="pill" style="background:#2b1d0e;color:#f85149;border:1px solid #da363366" title="' + e(r.apt_error || 'Unmet APT dependencies') + '">APT unmet deps</span> ';
            }
            h += '<tr style="border-top:' + (i ? '1px solid #21262d' : '0') + '">';
            h += '<td style="padding:8px 10px;min-width:220px;vertical-align:top">';
            if (r.series) h += '<span style="color:#d2a8ff;font-weight:600">PHP ' + e(r.series) + '</span> ';
            h += '<code style="color:#e6edf3;word-break:break-word">' + e(r.version) + '</code>';
            h += '<div style="font-size:0.72rem;color:#8b949e;margin-top:3px;word-break:break-word">' + e((r.sources || []).join(' · ').substring(0, 110)) + '</div></td>';
            h += '<td style="padding:8px 10px;vertical-align:top"><div style="display:flex;flex-direction:column;gap:4px;align-items:flex-start">' + tag + '</div></td>';
            let actBtn = '';
            const upv = r.upstream_version || r.version;
            if (!cur) {
                if (r.built_locally) {
                    actBtn += '<button type="button" class="btn" style="padding:2px 8px;font-size:0.74rem;border-color:#2ea04366;color:#3fb950;margin-right:4px" onclick="svcVerActivateBuilt(\'' + e(upv) + '\')">Select</button>';
                } else if (r.source_type === 'apt' && r.apt_installable !== false) {
                    actBtn += '<button type="button" class="btn" style="padding:2px 8px;font-size:0.74rem;margin-right:4px" onclick="svcVerSelect(' + i + ')">Select</button>';
                }
                if (r.source_build_available) {
                    actBtn += '<button type="button" class="btn" style="padding:2px 8px;font-size:0.74rem;border-color:#a371f766;color:#d2a8ff" onclick="svcVerSelectBuild(' + i + ')">' + (r.built_locally ? '🔨 Rebuild &amp; Select' : '🔨 Build') + '</button>';
                }
                if (!actBtn) {
                    actBtn = '<span style="font-size:0.72rem;color:#8b949e" title="' + e(r.apt_error || '') + '">Unavailable</span>';
                }
            } else if (r.built_locally && r.source_build_available) {
                actBtn = '<button type="button" class="btn" style="padding:2px 8px;font-size:0.74rem;border-color:#a371f766;color:#d2a8ff" onclick="svcVerSelectBuild(' + i + ')">🔨 Rebuild</button>';
            }
            h += '<td style="padding:6px 10px;text-align:right;white-space:nowrap">' + actBtn + '</td></tr>';
        });
        h += '</table></div>';
    }
    h += '<div id="svcVerConfirm"></div>';

    if (d.restore_point && d.restore_point.version) {
        h += '<div style="margin:8px 0;font-size:0.8rem;color:#8b949e">Previous version: <code>' + e(svcVerShort(d.restore_point.version)) + '</code> ';
        h += '<button type="button" class="btn" style="padding:2px 8px;font-size:0.74rem" onclick="svcVerApply(\'' + e(d.restore_point.package || '') + '\', \'' + e(d.restore_point.version) + '\')">↩ Restore previous</button></div>';
    }
    if ((d.history || []).length) {
        h += '<details style="margin-top:8px"><summary style="cursor:pointer;color:#8b949e;font-size:0.8rem">Version history</summary><div style="margin-top:6px;font-size:0.76rem;color:#8b949e">';
        d.history.forEach(x => {
            h += '<div style="padding:2px 0">' + e(x.ts || '') + ' - <b>' + e(x.action || '') + '</b> ' + (x.from ? e(svcVerShort(x.from)) + ' → ' + e(svcVerShort(x.to)) : '') + '</div>';
        });
        h += '</div></details>';
    }
    h += '<div id="svcVerResult" style="margin-top:12px">' + savedResult + '</div>';
    body.innerHTML = h;
}

function svcVerSelect(i) {
    const d = window._svcVer.data;
    const r = (d.versions || [])[i];
    if (!r) return;
    const e = secEscapeHtml;
    const down = r.direction === 'older';
    let h = '<div style="border:1px solid ' + (down ? '#d2992266' : '#2ea04366') + ';background:#0b1017;border-radius:8px;padding:12px;margin-bottom:8px">';
    h += '<div style="font-weight:600;margin-bottom:6px">' + (down ? '⬇️ Downgrade' : '⬆️ Upgrade') + ' to <code>' + e(svcVerShort(r.version)) + '</code>' + (r.series ? ' (PHP ' + e(r.series) + ')' : '') + '</div>';
    h += '<ul style="margin:0 0 8px 18px;padding:0;font-size:0.8rem;color:#c9d1d9">';
    h += '<li>Installs the exact version (and matching sibling packages) on the SD card, then restarts the service.</li>';
    h += '<li>The version is <b>pinned</b> - Patch All / updates will not change it until you unpin.</li>';
    h += '<li>If the install or restart fails, the previous version is restored automatically.</li>';
    if (down) h += '<li style="color:#f2cc60">Downgrades can be incompatible with existing configuration or data.</li>';
    if (d.backup_required) h += '<li style="color:#f2cc60">A full MariaDB backup is taken first (<code>/var/backups/wtc-mariadb</code>); the change is aborted if the backup fails.</li>';
    if (r.series && d.package && r.package !== d.package) h += '<li>Switches the active PHP-FPM series; the old PHP-FPM unit is stopped and disabled.</li>';
    if (d.family === 'nginx' || d.family === 'php') h += '<li>The web UI restarts briefly; this page re-checks automatically.</li>';
    h += '</ul>';
    h += '<div style="display:flex;gap:8px;justify-content:flex-end"><button type="button" class="btn" onclick="document.getElementById(\'svcVerConfirm\').innerHTML=\'\'">Cancel</button>';
    h += '<button type="button" class="btn-pri" style="background:#238636;border-color:#2ea043" onclick="svcVerApply(\'' + e(r.package) + '\', \'' + e(r.version) + '\')">Install this version</button></div></div>';
    document.getElementById('svcVerConfirm').innerHTML = h;
}

function svcVerActivateBuilt(ver) {
    if (window._svcVer.busy || !ver) return;
    if (!confirm('Switch ' + window._svcVer.unit + ' to the already-built ' + ver + ' binary?')) return;
    window._svcVer.busy = true;
    const e = secEscapeHtml;
    const before = svcVerGradeLetter();
    svcVerSetResult('<div style="color:#3fb950">⏳ Activating pre-built ' + e(ver) + '…</div>');
    svcVerPost({ action: 'service_activate_built', version: ver })
        .then(res => {
            if (!res || !res.ok) {
                window._svcVer.busy = false;
                svcVerSetResult('<div style="color:#f85149">❌ ' + e((res && res.error) || 'Failed to activate') + '</div>');
                return;
            }
            svcVerSetResult('<div style="color:#3fb950">✅ ' + e(res.message) + '</div><div id="svcVerGrade" style="margin-top:8px;color:#8b949e">⏳ Re-grading loaded services…</div>');
            const wait = res.restart_deferred ? 5500 : 800;
            setTimeout(() => svcVerRegrade(window._svcVer.unit, before, res, 0), wait);
        })
        .catch(err => {
            window._svcVer.busy = false;
            svcVerSetResult('<div style="color:#f85149">' + e(err.message || String(err)) + '</div>');
        });
}

function svcVerSelectBuild(i) {
    const d = window._svcVer.data;
    const r = (d.versions || [])[i];
    if (!r) return;
    const e = secEscapeHtml;
    const upv = r.upstream_version || r.version;
    let h = '<div style="border:1px solid #a371f766;background:#0b1017;border-radius:8px;padding:12px;margin-bottom:8px">';
    h += '<div style="font-weight:600;margin-bottom:6px">🔨 Build <code>' + e(upv) + '</code> from raw source</div>';
    h += '<ul style="margin:0 0 8px 18px;padding:0;font-size:0.8rem;color:#c9d1d9">';
    if (r.apt_error) h += '<li style="color:#f2cc60">APT reason: <code>' + e(r.apt_error) + '</code></li>';
    h += '<li>Downloads raw source from <code>' + e(r.tarball_url || '') + '</code></li>';
    h += '<li>Compiles on this Pi (<code>make -j</code>) and installs to <code>/opt/wtc-custom/' + e(d.family) + '/' + e(upv) + '</code> on the SD card (~1–6 min).</li>';
    h += '<li>Activates via a systemd drop-in so only this version runs, and pins it for CVE grading.</li>';
    h += '<li>You can switch back to any APT version at any time.</li>';
    h += '</ul>';
    h += '<div style="display:flex;gap:8px;justify-content:flex-end"><button type="button" class="btn" onclick="document.getElementById(\'svcVerConfirm\').innerHTML=\'\'">Cancel</button>';
    h += '<button type="button" class="btn-pri" style="background:#6e40c9;border-color:#a371f7" onclick="svcVerStartBuild(\'' + e(upv) + '\', \'' + e(r.tarball_url || '') + '\')">Download &amp; Build</button></div></div>';
    document.getElementById('svcVerConfirm').innerHTML = h;
}

function svcVerStartBuild(ver, url) {
    if (window._svcVer.busy || !ver) return;
    window._svcVer.busy = true;
    const e = secEscapeHtml;
    const before = svcVerGradeLetter();
    const conf = document.getElementById('svcVerConfirm');
    if (conf) conf.innerHTML = '';
    svcVerSetResult('<div style="color:#d2a8ff">🔨 Starting source build for ' + e(ver) + '…</div>');
    svcVerPost({ action: 'service_build_version', version: ver, tarball_url: url || '' })
        .then(res => {
            if (!res || !res.ok) {
                window._svcVer.busy = false;
                svcVerSetResult('<div style="color:#f85149">❌ ' + e((res && res.error) || 'Failed to start build') + '</div>');
                return;
            }
            svcVerPollBuild(window._svcVer.unit, ver, before);
        })
        .catch(err => {
            window._svcVer.busy = false;
            svcVerSetResult('<div style="color:#f85149">' + e(err.message || String(err)) + '</div>');
        });
}

function svcVerPollBuild(unit, ver, before) {
    const e = secEscapeHtml;
    fetch('/?action=service_build_status&service=' + encodeURIComponent(unit))
        .then(svcVerParse)
        .then(st => {
            if (!st || !st.ok) {
                setTimeout(() => svcVerPollBuild(unit, ver, before), 3000);
                return;
            }
            const pct = st.percent || 0;
            const logHtml = st.log_tail ? '<pre style="margin-top:8px;max-height:140px;overflow:auto;background:#010409;border:1px solid #30363d;padding:8px;border-radius:6px;font-size:0.72rem;color:#8b949e">' + e(st.log_tail) + '</pre>' : '';
            if (st.state === 'running') {
                svcVerSetResult('<div style="color:#d2a8ff">⏳ [' + pct + '%] ' + e(st.message || 'Building…') + '</div>' + logHtml);
                setTimeout(() => svcVerPollBuild(unit, ver, before), 2500);
            } else if (st.state === 'done') {
                svcVerSetResult('<div style="color:#3fb950">✅ ' + e(st.message || ('Built ' + ver)) + '</div><div id="svcVerGrade" style="margin-top:8px;color:#8b949e">⏳ Re-grading loaded services…</div>' + logHtml);
                setTimeout(() => svcVerRegrade(unit, before, { installed_version: ver }, 0), 3000);
            } else {
                window._svcVer.busy = false;
                svcVerSetResult('<div style="color:#f85149;border:1px solid #da363366;border-radius:8px;padding:10px">❌ ' + e(st.error || st.message || 'Build failed') + '</div>' + logHtml);
            }
        })
        .catch(() => setTimeout(() => svcVerPollBuild(unit, ver, before), 3000));
}

function svcVerPost(params) {
    const fd = new FormData();
    fd.append('csrf', '<?= h(csrf()) ?>');
    fd.append('is_ajax', '1');
    fd.append('service', window._svcVer.unit);
    Object.keys(params).forEach(k => fd.append(k, params[k]));
    return fetch('/?p=services', { method: 'POST', body: fd, headers: { 'X-Requested-With': 'XMLHttpRequest' } }).then(svcVerParse);
}

function svcVerSetResult(html) {
    const el = document.getElementById('svcVerResult');
    if (el) el.innerHTML = html;
}

function svcVerEnableRepo() {
    const vr = (window._svcVer.data && window._svcVer.data.vendor_repo) || {};
    if (!confirm('Add the third-party APT repository "' + (vr.name || '') + '" to this system?\n' + (vr.url || ''))) return;
    svcVerSetResult('<div style="color:#8b949e">⏳ Adding repository and refreshing package lists…</div>');
    svcVerPost({ action: 'service_enable_repo' }).then(res => {
        if (res && res.ok) { svcVerLoad(); }
        else svcVerSetResult('<div style="color:#f85149">' + secEscapeHtml((res && res.error) || 'Failed') + '</div>');
    }).catch(err => svcVerSetResult('<div style="color:#f85149">' + secEscapeHtml(err.message || String(err)) + '</div>'));
}

function svcVerRefresh() {
    svcVerSetResult('<div style="color:#8b949e">⏳ Running apt-get update… (can take up to a minute on a Pi)</div>');
    svcVerPost({ action: 'service_refresh_lists' }).then(res => {
        const errs = (res && res.update_errors) || [];
        const diag = (res && res.diagnostics) || [];
        svcVerLoad(true, () => {
            svcVerSetResult((errs.length
                ? '<div style="color:#d29922;font-size:0.8rem">⚠️ apt reported:<br><code style="white-space:pre-wrap">' + secEscapeHtml(errs.join('\n')) + '</code></div>'
                : '<div style="color:#3fb950;font-size:0.8rem">✅ Package lists refreshed.</div>') +
                (diag.length ? '<div style="margin-top:6px;font-size:0.76rem;color:#8b949e">Diagnostics:<br><code style="white-space:pre-wrap">' + secEscapeHtml(diag.join('\n')) + '</code></div>' : ''));
        });
    }).catch(err => svcVerSetResult('<div style="color:#f85149">' + secEscapeHtml(err.message || String(err)) + '</div>'));
}

function svcVerUnpin() {
    if (!confirm('Release the version pin? The service will follow normal updates and Patch All again.')) return;
    svcVerPost({ action: 'service_unpin' }).then(res => {
        if (res && res.ok) { svcVerLoad(); setTimeout(() => window.location.reload(), 1500); }
        else svcVerSetResult('<div style="color:#f85149">' + secEscapeHtml((res && res.error) || 'Failed') + '</div>');
    }).catch(err => svcVerSetResult('<div style="color:#f85149">' + secEscapeHtml(err.message || String(err)) + '</div>'));
}

function svcVerGradeLetter() {
    const el = document.getElementById('secGradeLetter');
    return el ? el.innerText.trim() : '?';
}

function svcVerApply(pkg, version) {
    if (window._svcVer.busy || !version) return;
    window._svcVer.busy = true;
    const e = secEscapeHtml;
    const before = svcVerGradeLetter();
    const conf = document.getElementById('svcVerConfirm');
    if (conf) conf.innerHTML = '';
    svcVerSetResult('<div style="color:#8b949e">⏳ Installing ' + e(svcVerShort(version)) + ' on the SD card and restarting the service… this can take several minutes on a Pi. Do not close this window.</div>');
    svcVerPost({ action: 'service_set_version', version: version, package: pkg || '' })
        .then(res => {
            if (!res || !res.ok) {
                window._svcVer.busy = false;
                svcVerSetResult('<div style="color:#f85149;border:1px solid #da363366;border-radius:8px;padding:10px">❌ ' + e((res && res.error) || 'Version change failed') + '</div>');
                return;
            }
            if (!res.changed) {
                window._svcVer.busy = false;
                svcVerSetResult('<div style="color:#3fb950">✅ ' + e(res.message || 'Already on this version') + '</div>');
                return;
            }
            svcVerSetResult('<div style="color:#3fb950">✅ ' + e(res.message) + '</div><div id="svcVerGrade" style="margin-top:8px;color:#8b949e">⏳ Re-grading loaded services…</div>');
            const wait = res.restart_deferred ? 5500 : 800;
            setTimeout(() => svcVerRegrade(res.unit || window._svcVer.unit, before, res, 0), wait);
        })
        .catch(err => {
            window._svcVer.busy = false;
            svcVerSetResult('<div style="color:#f85149">Request failed: ' + e(err.message || String(err)) + '. The change may still be in progress - reload this page in a minute.</div>');
        });
}

function svcVerRegrade(unit, before, res, attempt) {
    const e = secEscapeHtml;
    fetch('/?action=cve_check&unit=' + encodeURIComponent(unit) + '&version=installed&force=1')
        .then(svcVerParse)
        .then(data => {
            window._svcVer.busy = false;
            const g = document.getElementById('svcVerGrade');
            const rep = data && data.report;
            if (rep && typeof applySecurityReportSummary === 'function') applySecurityReportSummary(rep);
            const after = rep && rep.grade ? rep.grade : svcVerGradeLetter();
            const col = (rep && rep.grade_color) || '#58a6ff';
            const pend = data && typeof data.vulnerabilities_count === 'number' ? data.vulnerabilities_count : '?';
            if (g) g.innerHTML = '<div style="border:1px solid ' + col + '66;border-radius:8px;padding:10px;background:#0b1017">' +
                '<b>Grade against loaded services:</b> <span style="font-size:1.1rem">' + e(before) + ' → <b style="color:' + col + '">' + e(after) + '</b></span>' +
                (rep && rep.grade_label ? ' <span style="color:#8b949e">(' + e(rep.grade_label) + ')</span>' : '') +
                '<div style="font-size:0.8rem;color:#8b949e;margin-top:4px">' + e(unit) + ' now reports ' + e(String(pend)) + ' pending CVE(s) on ' + e(svcVerShort(res.installed_version)) + '.</div>' +
                '<div style="margin-top:8px"><button type="button" class="btn" onclick="window.location.reload()">Reload page</button></div></div>';
            svcVerLoad(true);
        })
        .catch(() => {
            if (attempt < 6) {
                setTimeout(() => svcVerRegrade(unit, before, res, attempt + 1), 2500);
            } else {
                window._svcVer.busy = false;
                const g = document.getElementById('svcVerGrade');
                if (g) g.innerHTML = '<span style="color:#d29922">Could not re-grade automatically - press Scan Vulnerabilities after the services finish restarting.</span> <button type="button" class="btn" onclick="window.location.reload()">Reload page</button>';
            }
        });
}

function repairServiceUnit(unit, name, btn) {
    if (!unit || !confirm('Diagnose and repair ' + (name || unit) + ' (' + unit + ')?')) return;
    const orig = btn ? btn.innerHTML : '';
    if (btn) { btn.disabled = true; btn.innerHTML = '⏳ Repairing…'; }
    const fd = new FormData();
    fd.append('csrf', '<?= h(csrf()) ?>');
    fd.append('action', 'service_repair');
    fd.append('service', unit);
    fd.append('is_ajax', '1');
    fetch('/?p=services', { method: 'POST', body: fd, headers: { 'X-Requested-With': 'XMLHttpRequest' } })
        .then(svcVerParse)
        .then(res => {
            if (res && res.ok) {
                const steps = (res.actions || []).length ? ('\n\nActions:\n- ' + res.actions.join('\n- ')) : '';
                alert((res.message || 'Repaired') + steps);
                window.location.reload();
            } else {
                const log = (res && res.log_tail) ? ('\n\nRecent logs:\n' + res.log_tail) : '';
                alert('Repair failed for ' + unit + ': ' + ((res && res.error) || 'Unknown error') + log);
                if (btn) { btn.disabled = false; btn.innerHTML = orig; }
            }
        })
        .catch(err => {
            alert('Repair request failed: ' + (err.message || err));
            if (btn) { btn.disabled = false; btn.innerHTML = orig; }
        });
}

// Close modal on escape
document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
        closeServiceVersionsModal();
        closeJournalModal();
        closeServicePatchModal();
        closePatchAllModal();
        hideSecTooltip();
    }
});
</script>
