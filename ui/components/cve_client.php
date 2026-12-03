<?php
declare(strict_types=1);

/**
 * CVE Threat Intelligence & Version-Range Matching Client
 * 
 * Provides universal version-range evaluation for CVE vulnerability detection
 * across all managed services (PHP, Nginx, MariaDB, OpenSSH, Redis, Samba, vsftpd, Avahi, Kernel, etc.).
 * Integrates with public threat intelligence feeds (Google OSV, Shodan CVEDB, FIRST EPSS, NVD)
 * with robust local caching (24h TTL) and offline resiliency.
 */

require_once __DIR__ . '/cve_library.php';

if (!function_exists('debian_part_compare')) {
    /**
     * Compares two component parts according to Debian Policy Manual section 5.6.12.
     * Alternates between non-digit strings and digit sequences.
     */
    function debian_part_compare(string $s1, string $s2): int {
        $i1 = 0; $i2 = 0;
        $len1 = strlen($s1); $len2 = strlen($s2);
        $charOrder = function(?string $c): int {
            if ($c === null || $c === '') return 0;
            if ($c === '~') return -1;
            if (ctype_alpha($c)) return ord($c);
            return ord($c) + 256;
        };

        while ($i1 < $len1 || $i2 < $len2) {
            // Compare non-digits
            while (($i1 < $len1 && !ctype_digit($s1[$i1])) || ($i2 < $len2 && !ctype_digit($s2[$i2]))) {
                $c1 = ($i1 < $len1 && !ctype_digit($s1[$i1])) ? $s1[$i1] : null;
                $c2 = ($i2 < $len2 && !ctype_digit($s2[$i2])) ? $s2[$i2] : null;
                $o1 = $charOrder($c1);
                $o2 = $charOrder($c2);
                if ($o1 !== $o2) return $o1 <=> $o2;
                if ($c1 !== null) $i1++;
                if ($c2 !== null) $i2++;
            }

            // Compare digits numerically
            $num1 = '';
            while ($i1 < $len1 && ctype_digit($s1[$i1])) $num1 .= $s1[$i1++];
            $num2 = '';
            while ($i2 < $len2 && ctype_digit($s2[$i2])) $num2 .= $s2[$i2++];

            $val1 = ltrim($num1, '0');
            $val2 = ltrim($num2, '0');
            if (strlen($val1) !== strlen($val2)) {
                return strlen($val1) <=> strlen($val2);
            }
            if ($val1 !== $val2) {
                return strcmp($val1, $val2);
            }
        }
        return 0;
    }
}

if (!function_exists('debian_version_compare')) {
    /**
     * Authoritative Debian & Ubuntu package version comparison: [epoch:]upstream_version[-debian_revision].
     * Supports Debian security backports, Ubuntu USN revisions (-0ubuntu1.5), and OpenSSH p levels.
     */
    function debian_version_compare(string $v1, string $v2): int {
        // Handle epochs
        $epoch1 = 0; $epoch2 = 0;
        $hasEpoch1 = false; $hasEpoch2 = false;
        if (str_contains($v1, ':')) { [$e, $v1] = explode(':', $v1, 2); $epoch1 = (int)$e; $hasEpoch1 = true; }
        if (str_contains($v2, ':')) { [$e, $v2] = explode(':', $v2, 2); $epoch2 = (int)$e; $hasEpoch2 = true; }
        if ($hasEpoch1 && $hasEpoch2 && $epoch1 !== $epoch2) {
            return $epoch1 <=> $epoch2;
        }

        // Handle debian revisions
        $rev1 = ''; $rev2 = '';
        $lastDash1 = strrpos($v1, '-');
        if ($lastDash1 !== false) {
            $rev1 = substr($v1, $lastDash1 + 1);
            $v1 = substr($v1, 0, $lastDash1);
        }
        $lastDash2 = strrpos($v2, '-');
        if ($lastDash2 !== false) {
            $rev2 = substr($v2, $lastDash2 + 1);
            $v2 = substr($v2, 0, $lastDash2);
        }

        $cmpUpstream = debian_part_compare($v1, $v2);
        if ($cmpUpstream !== 0) {
            return $cmpUpstream;
        }
        if ($lastDash1 !== false || $lastDash2 !== false) {
            if ($lastDash1 === false) return -1;
            if ($lastDash2 === false) return 1;
            return debian_part_compare($rev1, $rev2);
        }
        return 0;
    }
}

if (!function_exists('cve_normalize_version')) {
    /**
     * Normalizes version strings from package queries, dpkg-query, or binary outputs.
     * Preserves distro security revisions (e.g. 8.5.4-0ubuntu1.5, 1.22.1-9+deb12u1, 9.2p1-2+deb12u2).
     */
    function cve_normalize_version(string $rawVer): string {
        $raw = trim($rawVer);
        if ($raw === '' || $raw === 'installed' || $raw === 'unknown' || $raw === '0.0.0') {
            return '';
        }

        // Strip leading daemon names e.g. "nginx/", "OpenSSH_", "PHP "
        $raw = preg_replace('/^(?:php|nginx|openssh|mariadb|mysql|redis|samba|vsftpd|avahi|systemd)[\/_\s]+/i', '', $raw);
        $raw = preg_replace('/-mariadb-/i', '-', $raw);

        // Strip trailing extra text e.g. " (cli) (built: ...)" or " Debian-..."
        $raw = preg_replace('/\s+.*$/', '', $raw);
        if (preg_match('/^([0-9]+:)?([0-9]+[0-9a-z.+~-]*)/i', $raw, $m)) {
            return strtolower($m[0]);
        }

        return strtolower($raw);
    }
}

if (!function_exists('cve_compare_versions')) {
    /**
     * Version comparison supporting Debian/Ubuntu package revisions, epochs, and semver.
     * Returns: -1 if v1 < v2, 0 if v1 == v2, 1 if v1 > v2
     */
    function cve_compare_versions(string $v1, string $v2): int {
        $v1Norm = cve_normalize_version($v1);
        $v2Norm = cve_normalize_version($v2);
        if ($v1Norm === '' && $v2Norm === '') return 0;
        if ($v1Norm === '') return -1;
        if ($v2Norm === '') return 1;
        return debian_version_compare($v1Norm, $v2Norm);
    }
}

if (!function_exists('is_cve_relevant_to_version')) {
    /**
     * Determines whether an advisory applies to the installed version's major.minor branch.
     * Prevents older vulnerabilities (e.g. PHP 8.1/8.2 CGI flaws) from erroneously appearing on newer branches (PHP 8.5).
     */
    function is_cve_relevant_to_version(string $installedVersion, array $cve): bool {
        if (empty($cve['affected_ranges'])) {
            return true;
        }

        $raw = trim($installedVersion);
        if ($raw === '' || $raw === 'installed' || $raw === '0.0.0' || $raw === 'unknown') {
            return false;
        }

        $instNorm = cve_normalize_version($raw);
        if ($instNorm === '') {
            return false;
        }
        $instBranch = '';
        $vWithoutEpoch = preg_replace('/^[0-9]+:/', '', $instNorm);
        if (preg_match('/^([0-9]+\.[0-9]+)/', $vWithoutEpoch, $m)) {
            $instBranch = $m[1];
        } elseif (preg_match('/^([0-9]+)/', $vWithoutEpoch, $m)) {
            $instBranch = $m[1];
        }

        foreach ($cve['affected_ranges'] as $range) {
            if (!empty($range['prefix'])) {
                $pfx = rtrim((string)$range['prefix'], '.*');
                if ($pfx === $instBranch || str_starts_with($instNorm, $pfx . '.') || $instNorm === $pfx) {
                    return true;
                }
                continue;
            }

            $from = !empty($range['from']) ? cve_normalize_version((string)$range['from']) : '';
            $before = !empty($range['before']) ? cve_normalize_version((string)$range['before']) : '';

            if ($from !== '') {
                $fromBranch = '';
                if (preg_match('/^([0-9]+\.[0-9]+)/', $from, $m)) $fromBranch = $m[1];
                if ($fromBranch !== '' && $instBranch !== '' && cve_compare_versions($instBranch, $fromBranch) < 0) {
                    continue;
                }
            }

            if ($before !== '') {
                $beforeBranch = '';
                if (preg_match('/^([0-9]+\.[0-9]+)/', $before, $m)) $beforeBranch = $m[1];
                if ($beforeBranch !== '' && $instBranch !== '' && cve_compare_versions($instBranch, $beforeBranch) > 0) {
                    continue;
                }
            }

            return true;
        }

        return false;
    }
}

if (!function_exists('version_in_affected_range')) {
    /**
     * Determines whether an installed version falls within any of the specified affected range specifications.
     * 
     * Supports range criteria formats:
     *   1. "from" and "before": e.g. ['from' => '8.5.0', 'before' => '8.5.12']
     *   2. "prefix" and "before": e.g. ['prefix' => '8.5.*', 'before' => '8.5.12']
     *   3. "less_than": e.g. ['before' => '1.25.3']
     *   4. "exact": e.g. ['exact' => '1.22.1']
     */
    function version_in_affected_range(string $installedVersion, array $rangeSpecs, ?array &$matchedRange = null): bool {
        $inst = cve_normalize_version($installedVersion);
        if ($inst === '' || $inst === '0.0.0') {
            return false;
        }
        $instWithoutEpoch = preg_replace('/^[0-9]+:/', '', $inst);

        foreach ($rangeSpecs as $range) {
            // Distro-frozen advisories (without an upstream fix mark) do not apply to upstream vendor packages
            // (nginx.org ~noble, mariadb.org +maria~ubu, redis.io rl1~, ondrej/sury PHP sury.org / +0~)
            if (!empty($range['branch_distro_only'])) {
                $isUpstreamVendorPkg = str_contains($instWithoutEpoch, 'sury.org')
                    || str_contains($instWithoutEpoch, '+maria~')
                    || str_contains($instWithoutEpoch, 'rl1~')
                    || str_contains($instWithoutEpoch, '+0~')
                    || (!str_contains($instWithoutEpoch, 'ubuntu') && !str_contains($instWithoutEpoch, '+deb') && str_contains($instWithoutEpoch, '~'));
                if ($isUpstreamVendorPkg) {
                    continue;
                }
            }
            $matched = true;

            // Prefix match (e.g. "8.5.*" matches any 8.5.x version)
            if (!empty($range['prefix'])) {
                $pfx = rtrim((string)$range['prefix'], '.*');
                if (!str_starts_with($instWithoutEpoch, $pfx . '.') && $instWithoutEpoch !== $pfx && !str_starts_with($instWithoutEpoch, $pfx . '-')) {
                    $matched = false;
                }
            }

            // Lower bound "from" / "introduced" (inclusive)
            if ($matched && !empty($range['from'])) {
                $fromVer = cve_normalize_version((string)$range['from']);
                if (cve_compare_versions($inst, $fromVer) < 0) {
                    $matched = false;
                }
            }

            // Lower bound "after" (exclusive)
            if ($matched && !empty($range['after'])) {
                $afterVer = cve_normalize_version((string)$range['after']);
                if (cve_compare_versions($inst, $afterVer) <= 0) {
                    $matched = false;
                }
            }

            // Upper bound "before" / "fixed" (exclusive)
            if ($matched && !empty($range['before'])) {
                $beforeVer = cve_normalize_version((string)$range['before']);
                if (cve_compare_versions($inst, $beforeVer) >= 0) {
                    $matched = false;
                }
            }

            // Upper bound "at_or_before" (inclusive)
            if ($matched && !empty($range['at_or_before'])) {
                $atOrBeforeVer = cve_normalize_version((string)$range['at_or_before']);
                if (cve_compare_versions($inst, $atOrBeforeVer) > 0) {
                    $matched = false;
                }
            }

            // Exact single version match (supports both full string and upstream base match for CPEs)
            if ($matched && !empty($range['exact'])) {
                $exactVer = cve_normalize_version((string)$range['exact']);
                $instBase = preg_replace('/-[^-]+$/', '', $instWithoutEpoch);
                $exactWithoutEpoch = preg_replace('/^[0-9]+:/', '', $exactVer);
                if ($inst !== $exactVer && (str_contains($exactVer, '-') || $instBase !== $exactWithoutEpoch)) {
                    $matched = false;
                }
            }

            if ($matched) {
                $matchedRange = $range;
                return true;
            }
        }

        return false;
    }
}

if (!function_exists('fetch_live_osv_advisories')) {
    /**
     * Fetches authentic live vulnerability advisories for an OS package from Google OSV API.
     */
    function fetch_live_osv_advisories(string $pkgName, string $ecosystem = 'Debian', ?string $hostOsKey = null): array {
        $url = 'https://api.osv.dev/v1/query';
        $ctx = stream_context_create([
            'http' => [
                'method' => 'POST',
                'header' => "Content-Type: application/json\r\nUser-Agent: WTC-PiLab/1.2\r\n",
                'content' => json_encode(['package' => ['name' => $pkgName, 'ecosystem' => $ecosystem]]),
                'timeout' => 3.0,
                'ignore_errors' => true
            ]
        ]);

        $raw = @file_get_contents($url, false, $ctx);
        if (!$raw) {
            return [];
        }

        $json = json_decode($raw, true);
        if (empty($json['vulns']) || !is_array($json['vulns'])) {
            return [];
        }

        $results = [];
        foreach ($json['vulns'] as $v) {
            $rawId = (string)($v['id'] ?? '');
            $cveIds = [];
            foreach (['aliases', 'related'] as $relField) {
                if (!empty($v[$relField]) && is_array($v[$relField])) {
                    foreach ($v[$relField] as $alias) {
                        $aStr = strtoupper(trim((string)$alias));
                        if (str_starts_with($aStr, 'UBUNTU-CVE-')) $aStr = substr($aStr, 7);
                        if (str_starts_with($aStr, 'DEBIAN-CVE-')) $aStr = substr($aStr, 7);
                        if (preg_match('/^CVE-[0-9]{4}-[0-9]{4,}$/', $aStr) && !in_array($aStr, $cveIds, true)) {
                            $cveIds[] = $aStr;
                        }
                    }
                }
            }
            if (empty($cveIds)) {
                $id = $rawId;
                if (str_starts_with($id, 'UBUNTU-CVE-')) $id = substr($id, 7);
                if (str_starts_with($id, 'DEBIAN-CVE-')) $id = substr($id, 7);
                if ($id === '') continue;
                $cveIds = [$id];
            }
            $id = $cveIds[0];

            $summary = trim((string)($v['summary'] ?? (isset($v['details']) ? substr($v['details'], 0, 160) : 'Security Advisory ' . $id)));
            $desc = trim((string)($v['details'] ?? $summary));

            $cvss = 7.5;
            $severity = 'high';
            if (!empty($v['database_specific']['severity'])) {
                $s = strtolower((string)$v['database_specific']['severity']);
                if ($s === 'critical') { $cvss = 9.8; $severity = 'critical'; }
                elseif ($s === 'high') { $cvss = 7.5; $severity = 'high'; }
                elseif ($s === 'medium') { $cvss = 5.5; $severity = 'medium'; }
                elseif ($s === 'low') { $cvss = 3.5; $severity = 'low'; }
            }

            $fixedVer = '';
            $ranges = [];
            $distroFixed = [];
            $targetPkgLower = strtolower($pkgName);
            $targetEcoLower = strtolower($ecosystem);
            $hostKeyLower = strtolower(trim((string)($hostOsKey ?? '')));
            if ($hostKeyLower === '' && preg_match('/^(debian|ubuntu):([0-9.]+)/', $targetEcoLower, $hm)) {
                $hostKeyLower = $hm[1] . ':' . $hm[2];
            }
            foreach ($v['affected'] ?? [] as $aff) {
                $affPkg = strtolower((string)($aff['package']['name'] ?? ''));
                if ($affPkg !== '' && $affPkg !== $targetPkgLower) {
                    // Reject unrelated packages bundled in multi-package OS advisories (e.g. apache2/openssl in an nginx CVE)
                    continue;
                }
                $affEco = strtolower((string)($aff['package']['ecosystem'] ?? ''));
                if (str_contains($affEco, ':pro:')) {
                    // Skip paid Ubuntu Pro/ESM-only entries on standard Ubuntu hosts
                    continue;
                }
                $ecoKey = '';
                if (preg_match('/^(debian|ubuntu):([0-9.]+)/', $affEco, $em)) {
                    $ecoKey = $em[1] . ':' . $em[2];
                } elseif (preg_match('/^(debian|ubuntu):([0-9.]+)/', $targetEcoLower, $em)) {
                    $ecoKey = $em[1] . ':' . $em[2];
                }
                if ($hostKeyLower !== '' && $ecoKey !== '' && $ecoKey !== $hostKeyLower) {
                    // Never leak sibling OS release ranges (e.g. Ubuntu:22.04:LTS / Debian:13) onto this host release
                    continue;
                }
                foreach ($aff['ranges'] ?? [] as $r) {
                    $from = '';
                    $before = '';
                    $atOrBefore = '';
                    foreach ($r['events'] ?? [] as $ev) {
                        if (isset($ev['introduced'])) $from = (string)$ev['introduced'];
                        if (isset($ev['fixed'])) {
                            $before = (string)$ev['fixed'];
                            if ($fixedVer === '') $fixedVer = $before;
                        }
                        if (isset($ev['last_affected'])) {
                            $atOrBefore = (string)$ev['last_affected'];
                        }
                    }
                    if ($before !== '') {
                        if ($ecoKey !== '' && !isset($distroFixed[$ecoKey])) {
                            $distroFixed[$ecoKey] = $before;
                        }
                        $ranges[] = [
                            'from' => $from,
                            'before' => $before,
                            'display' => ($from !== '' && $from !== '0' ? "$from <= v < $before" : "< $before")
                        ];
                    } elseif ($atOrBefore !== '') {
                        $ranges[] = [
                            'from' => $from,
                            'at_or_before' => $atOrBefore,
                            'display' => ($from !== '' && $from !== '0' ? "$from <= v <= $atOrBefore" : "<= $atOrBefore")
                        ];
                    } elseif ($from !== '' && $from !== '0' && $hostKeyLower !== '' && $ecoKey === $hostKeyLower) {
                        // Only accept open-ended unfixed ranges from the exact host OS release ecosystem
                        $ranges[] = [
                            'from' => $from,
                            'branch_distro_only' => true,
                            'display' => ">= $from (unfixed)"
                        ];
                    }
                }
                if (empty($ranges) && !empty($aff['versions']) && is_array($aff['versions'])) {
                    foreach (array_slice($aff['versions'], 0, 20) as $exactVer) {
                        $exactStr = trim((string)$exactVer);
                        if ($exactStr !== '') {
                            $ranges[] = [
                                'exact' => $exactStr,
                                'display' => "== $exactStr"
                            ];
                        }
                    }
                }
            }

            if (empty($ranges) && empty($distroFixed)) {
                continue;
            }

            foreach ($cveIds as $emitId) {
                $results[] = [
                    'id' => $emitId,
                    'cvss' => $cvss,
                    'severity' => $severity,
                    'epss' => 0.0,
                    'cisa_kev' => false,
                    'title' => $summary,
                    'desc' => $desc,
                    'affected_ranges' => $ranges,
                    'distro_fixed' => $distroFixed,
                    'fixed_version' => $fixedVer !== '' ? "$fixedVer+" : 'Distro security update',
                    'mitigation' => 'Upgrade package via apt-get or 1-click Services Monitor patch.'
                ];
            }
        }

        return $results;
    }
}

if (!function_exists('get_cve_threat_catalog')) {
    /**
     * Database-backed Threat Intelligence Catalog.
     *
     * Reads cached advisories strictly from the SQLite database (`cve_advisories` table).
     * When `$forceFresh` is true, fetches live threat intelligence feeds (Google OSV,
     * Ubuntu Security API, Shodan CVEDB) and upserts them into the database.
     * Contains zero hardcoded CVE or signature arrays.
     */
    function get_cve_threat_catalog(bool $forceFresh = false, ?string $targetCategory = null): array {
        $pdo = wtc_security_db();
        if (!$forceFresh) {
            return $pdo ? wtc_db_load_cve_catalog($targetCategory) : [];
        }

        $osInfo = wtc_detect_os_release();
        $ecosystem = $osInfo['osv_ecosystem'] ?? 'Debian';
        $baseEcosystem = str_contains($ecosystem, ':') ? explode(':', $ecosystem, 2)[0] : $ecosystem;

        // Detect installed PHP version if running
        $activePhpMajorMinor = '8.2';
        if (defined('PHP_MAJOR_VERSION') && defined('PHP_MINOR_VERSION')) {
            $activePhpMajorMinor = PHP_MAJOR_VERSION . '.' . PHP_MINOR_VERSION;
        }

        $phpPkgs = ["php$activePhpMajorMinor"];
        foreach ((array)@glob('/etc/php/*', GLOB_ONLYDIR) as $phpDir) {
            $b = basename($phpDir);
            if (preg_match('/^\d+\.\d+$/', $b) && !in_array("php$b", $phpPkgs, true)) {
                $phpPkgs[] = "php$b";
            }
        }

        // Dynamic OS service -> upstream package / product mapping for live API queries
        $servicePkgMap = [
            'nginx' => ['nginx'],
            'mariadb' => ['mariadb', 'mariadb-10.11', 'mariadb-10.5'],
            'ssh' => ['openssh', 'openssh-server'],
            'smbd' => ['samba'],
            'redis' => ['redis', 'redis-server'],
            'vsftpd' => ['vsftpd'],
            'avahi' => ['avahi', 'avahi-daemon'],
            'php' => $phpPkgs
        ];

        $targets = $servicePkgMap;
        if ($targetCategory !== null) {
            $targets = isset($servicePkgMap[$targetCategory])
                ? [$targetCategory => $servicePkgMap[$targetCategory]]
                : [];
        }

        $totalSynced = 0;
        foreach ($targets as $catKey => $pkgs) {
            $collected = [];
            $mergeAdv = static function (array $adv) use (&$collected): void {
                $id = (string)($adv['id'] ?? '');
                if ($id === '') return;
                if (!isset($collected[$id])) {
                    $collected[$id] = $adv;
                    return;
                }
                if (!empty($adv['distro_fixed']) && is_array($adv['distro_fixed'])) {
                    $collected[$id]['distro_fixed'] = array_merge(
                        is_array($collected[$id]['distro_fixed'] ?? null) ? $collected[$id]['distro_fixed'] : [],
                        $adv['distro_fixed']
                    );
                }
                if (!empty($adv['affected_ranges']) && is_array($adv['affected_ranges'])) {
                    $existingRanges = is_array($collected[$id]['affected_ranges'] ?? null) ? $collected[$id]['affected_ranges'] : [];
                    $seenR = [];
                    foreach ($existingRanges as $er) {
                        $seenR[json_encode($er)] = true;
                    }
                    foreach ($adv['affected_ranges'] as $nr) {
                        $k = json_encode($nr);
                        if (!isset($seenR[$k])) {
                            $existingRanges[] = $nr;
                            $seenR[$k] = true;
                        }
                    }
                    $collected[$id]['affected_ranges'] = $existingRanges;
                }
                if ((float)($collected[$id]['cvss'] ?? 0) <= 0 && !empty($adv['cvss'])) {
                    $collected[$id]['cvss'] = $adv['cvss'];
                    $collected[$id]['severity'] = $adv['severity'] ?? $collected[$id]['severity'];
                }
            };

            $hostOsKey = (string)($osInfo['os_key'] ?? '');
            $ecosystemsChain = [$ecosystem];
            if (str_ends_with($ecosystem, ':LTS')) {
                $ecosystemsChain[] = substr($ecosystem, 0, -4);
            }
            if ($baseEcosystem !== '' && !in_array($baseEcosystem, $ecosystemsChain, true)) {
                $ecosystemsChain[] = $baseEcosystem;
            }

            foreach ($pkgs as $pkg) {
                // 1. Live Google OSV ecosystem feed: prefer release-qualified ecosystem (e.g. Ubuntu:26.04:LTS), fall back safely filtered by hostOsKey
                $vulns = [];
                $usedEco = $ecosystem;
                foreach ($ecosystemsChain as $tryEco) {
                    $vulns = fetch_live_osv_advisories($pkg, $tryEco, $hostOsKey);
                    if (!empty($vulns)) {
                        $usedEco = $tryEco;
                        break;
                    }
                }
                foreach ($vulns as $v) {
                    $v['source'] = 'osv_' . strtolower($usedEco);
                    $mergeAdv($v);
                }

                // 2. Live Ubuntu Security API feed when host is Ubuntu
                if (($osInfo['id'] ?? '') === 'ubuntu') {
                    foreach (wtc_fetch_ubuntu_security_feed($pkg, $osInfo) as $uv) {
                        $mergeAdv($uv);
                    }
                }
            }

            // 3. Live NIST NVD v2 & Shodan CVEDB upstream feeds for canonical product names
            $productQuery = ($catKey === 'ssh') ? 'openssh' : (($catKey === 'smbd') ? 'samba' : (($catKey === 'avahi') ? 'avahi' : $catKey));
            foreach (wtc_fetch_nvd_product_feed($productQuery) as $nv) {
                $mergeAdv($nv);
            }
            foreach (wtc_fetch_shodan_product_feed($productQuery) as $sv) {
                $mergeAdv($sv);
            }

            // 4. On Ubuntu hosts, enrich ONLY upstream NVD/Shodan CVEs that actually match this host's
            //    installed package version and lack Ubuntu release status (keeps --cve-sync fast: ~2-5 calls
            //    instead of hundreds of irrelevant historical CVEs).
            if (($osInfo['id'] ?? '') === 'ubuntu' && function_exists('wtc_enrich_ubuntu_cve_status')) {
                $unitForCat = [
                    'nginx' => 'nginx.service',
                    'mariadb' => 'mariadb.service',
                    'ssh' => 'ssh.service',
                    'smbd' => 'smbd.service',
                    'redis' => 'redis-server.service',
                    'vsftpd' => 'vsftpd.service',
                    'avahi' => 'avahi-daemon.service',
                    'php' => 'php' . $activePhpMajorMinor . '-fpm.service',
                ][$catKey] ?? '';
                $installedForCat = ($unitForCat !== '' && function_exists('resolve_service_version'))
                    ? resolve_service_version($unitForCat)
                    : '';
                $instNormCat = $installedForCat !== '' ? cve_normalize_version($installedForCat) : '';
                if ($instNormCat !== '') {
                    $enrichedCalls = 0;
                    foreach ($collected as $cid => &$cItem) {
                        if ($enrichedCalls >= 10) break;
                        if (!preg_match('/^CVE-[0-9]{4}-[0-9]{4,}$/i', (string)$cid)) continue;
                        $df = is_array($cItem['distro_fixed'] ?? null) ? $cItem['distro_fixed'] : [];
                        $hasHostStatus = ($hostOsKey !== '' && (isset($df[$hostOsKey]) || !empty($df['__not_affected_' . $hostOsKey])));
                        if ($hasHostStatus) continue;
                        if (empty($cItem['affected_ranges']) || !version_in_affected_range($instNormCat, $cItem['affected_ranges'])) {
                            continue;
                        }
                        $enrichedCalls++;
                        $extraFixed = wtc_enrich_ubuntu_cve_status((string)$cid, $pkgs, $osInfo);
                        if (!empty($extraFixed)) {
                            $cItem['distro_fixed'] = array_merge($df, $extraFixed);
                        }
                    }
                    unset($cItem);
                }
            }

            if ($pdo) {
                $totalSynced += wtc_db_upsert_cve_advisories($pdo, $catKey, array_values($collected), 'live_feed', true);
            }
        }

        if ($pdo && $totalSynced > 0) {
            $logStmt = $pdo->prepare("
                INSERT INTO feed_sync_log (feed_key, feed_url, last_sync, status, record_count)
                VALUES (:k, :u, :t, :s, :c)
                ON CONFLICT(feed_key) DO UPDATE SET
                    last_sync = excluded.last_sync,
                    status = excluded.status,
                    record_count = excluded.record_count
            ");
            $logStmt->execute([
                ':k' => $targetCategory ?? 'all_services',
                ':u' => 'https://api.osv.dev/v1/query + ubuntu.com + cvedb.shodan.io',
                ':t' => time(),
                ':s' => 'ok',
                ':c' => $totalSynced,
            ]);
        }

        return $pdo ? wtc_db_load_cve_catalog($targetCategory) : [];
    }
}

if (!function_exists('service_stack_family')) {
    /**
     * Stack-component family for a unit (nginx, php, mariadb, redis) or '' when version selection
     * is not offered. Mirrors svc_family() in 02-manage-site.sh.
     */
    function service_stack_family(string $unit): string {
        $u = strtolower(preg_replace('/\.service$/', '', trim($unit)));
        if (preg_match('/\.(socket|timer|path|target)$/', $u) || str_contains($u, '@')) return '';
        if ($u === 'nginx') return 'nginx';
        if ($u === 'php' || $u === 'php-fpm' || preg_match('/^php[0-9]+(\.[0-9]+)?-fpm$/', $u)) return 'php';
        if (in_array($u, ['mariadb', 'mysql', 'mysqld'], true)) return 'mariadb';
        if (in_array($u, ['redis', 'redis-server'], true)) return 'redis';
        return '';
    }
}

if (!function_exists('service_is_stack_unit')) {
    function service_is_stack_unit(string $unit): bool {
        return service_stack_family($unit) !== '';
    }
}

if (!function_exists('service_pin_info')) {
    /**
     * Returns the user-selected version pin for the unit's stack family
     * (from /var/lib/wtc-web/service_versions.json) or null when not pinned.
     */
    function service_pin_info(string $unit): ?array {
        static $state = null;
        $fam = service_stack_family($unit);
        if ($fam === '') return null;
        if ($state === null) {
            $raw = @file_get_contents('/var/lib/wtc-web/service_versions.json');
            $d = $raw !== false ? json_decode($raw, true) : null;
            $state = is_array($d) && is_array($d['pins'] ?? null) ? $d['pins'] : [];
        }
        $p = $state[$fam] ?? null;
        return (is_array($p) && !empty($p['version'])) ? $p : null;
    }
}

if (!function_exists('get_applied_patches')) {
    /**
     * Reads applied security patch receipts from persistent storage.
     */
    function get_applied_patches(bool $forceFresh = false): array {
        static $cached = null;
        if (!$forceFresh && $cached !== null) {
            return $cached;
        }
        $paths = [
            '/etc/wtc-web/applied_patches.json',
            '/opt/wtc-web/applied_patches.json',
            '/var/lib/wtc-web/applied_patches.json',
            '/mnt/ramdisk/applied_patches.json',
            '/tmp/applied_patches.json',
            sys_get_temp_dir() . '/applied_patches.json',
            sys_get_temp_dir() . '/wtc_applied_patches.json'
        ];
        $merged = [];
        foreach ($paths as $p) {
            if (file_exists($p)) {
                $raw = @file_get_contents($p);
                $d = json_decode($raw, true);
                if (is_array($d)) {
                    $merged = array_merge($merged, $d);
                }
            }
        }
        $cached = $merged;
        return $merged;
    }
}

if (!function_exists('is_cve_patched')) {
    /**
     * Checks if a specific CVE or service unit has an applied patch/hardening receipt.
     * Enforces strict anti-downgrade and live installed version checks:
     * - Receipts are invalidated if the current installed version is in the CVE's affected range.
     * - Receipts are invalidated if the service was downgraded below a previously verified release.
     * - Generic wildcard receipts ('ALL') cannot mask unpatched package binary CVEs.
     */
    function is_cve_patched(string $unit, string $cveId, string $installedVer = '', ?array $cveInfo = null, bool $forceFresh = false): bool {
        $patches = get_applied_patches($forceFresh);
        if (empty($patches)) {
            return false;
        }

        $u = strtolower(preg_replace('/\.(service|socket|timer|path|target)$/', '', trim($unit)));
        $c = strtoupper(trim($cveId));
        $instNorm = cve_normalize_version($installedVer);

        // Determine if the current installed version is still provably affected by this CVE
        $isStillAffectedByVersion = false;
        if (is_array($cveInfo) && !wtc_is_distro_cve_fixed($installedVer, $cveInfo)) {
            if (!empty($cveInfo['affected_ranges']) && $instNorm !== '') {
                $isStillAffectedByVersion = version_in_affected_range($instNorm, $cveInfo['affected_ranges']);
            }
        }

        // Check whether an official package upgrade is pending in apt repositories
        $candVer = resolve_service_candidate_version($unit);
        $candNorm = cve_normalize_version($candVer);
        $hasPendingUpgrade = ($candNorm !== '' && $instNorm !== '' && cve_compare_versions($instNorm, $candNorm) < 0);

        foreach ($patches as $p) {
            $pu = strtolower(preg_replace('/\.(service|socket|timer|path|target)$/', '', trim((string)($p['unit'] ?? ''))));
            $pc = strtoupper(trim((string)($p['cve'] ?? '')));
            $pVer = trim((string)($p['version'] ?? ''));

            $unitMatches = ($pu === 'all' || $pu === '*' || $pu === $u);
            if (!$unitMatches && (str_starts_with($u, 'php') && str_starts_with($pu, 'php'))) {
                $unitMatches = true;
            }
            if (!$unitMatches && ((str_starts_with($u, 'mariadb') || str_starts_with($u, 'mysql')) && ($pu === 'mariadb' || $pu === 'mysql'))) {
                $unitMatches = true;
            }
            if (!$unitMatches && ((str_starts_with($u, 'ssh') || str_starts_with($u, 'openssh')) && (str_starts_with($pu, 'ssh') || str_starts_with($pu, 'openssh')))) {
                $unitMatches = true;
            }
            if (!$unitMatches && (str_starts_with($u, 'redis') && str_starts_with($pu, 'redis'))) {
                $unitMatches = true;
            }
            if (!$unitMatches && ((str_starts_with($u, 'smbd') || str_starts_with($u, 'samba')) && (str_starts_with($pu, 'smbd') || str_starts_with($pu, 'samba')))) {
                $unitMatches = true;
            }
            if (!$unitMatches && (str_starts_with($u, 'avahi') && str_starts_with($pu, 'avahi'))) {
                $unitMatches = true;
            }
            if (!$unitMatches && (str_starts_with($u, 'systemd') && (str_starts_with($pu, 'systemd') || $pu === 'system'))) {
                $unitMatches = true;
            }

            if ($unitMatches) {
                // Anti-downgrade check: Only compare numeric package version receipts (skip config flags like hardened, ssl_session_tickets_off, permit_tunnel_no, 127.0.0.1)
                if ($pu !== 'all' && $pu !== '*' && $instNorm !== '' && $pVer !== '' && $pVer !== '127.0.0.1' && preg_match('/^[0-9]+(?::[0-9]+)?\.[0-9]/', $pVer)) {
                    $pVerNorm = cve_normalize_version($pVer);
                    if ($pVerNorm !== '' && preg_match('/^[0-9]/', $pVerNorm) && cve_compare_versions($instNorm, $pVerNorm) < 0) {
                        return false;
                    }
                }

                // Generic wildcard receipts ('ALL', '*', 'PACKAGE_UPGRADE') must NEVER suppress a CVE
                // whose affected version range still matches the currently installed binary version.
                if ($pc === 'ALL' || $pc === '*' || $pc === 'PACKAGE_UPGRADE') {
                    if ($hasPendingUpgrade || $isStillAffectedByVersion) {
                        continue;
                    }
                    return true;
                }

                if ($pc !== '' && $pc === $c) {
                    return true;
                }
            }
        }
        return false;
    }
}

if (!function_exists('check_service_downgrade')) {
    /**
     * Checks if a service unit's installed version has been downgraded below
     * a previously patched/verified package release.
     * Returns an array with downgrade details or null if clean.
     */
    function check_service_downgrade(string $unit, string $installedVer, bool $forceFresh = false): ?array {
        $instNorm = cve_normalize_version($installedVer);
        if ($instNorm === '' || $instNorm === '0.0.0') {
            return null;
        }

        $patches = get_applied_patches($forceFresh);
        if (empty($patches)) {
            return null;
        }

        $u = strtolower(preg_replace('/\.(service|socket|timer|path|target)$/', '', trim($unit)));
        $highestRecordedVer = '';

        foreach ($patches as $p) {
            $pu = strtolower(preg_replace('/\.(service|socket|timer|path|target)$/', '', trim((string)($p['unit'] ?? ''))));
            if ($pu === 'all' || $pu === '*') {
                continue;
            }
            $unitMatches = ($pu === $u);
            if (!$unitMatches && (str_starts_with($u, 'php') && str_starts_with($pu, 'php'))) $unitMatches = true;
            if (!$unitMatches && ((str_starts_with($u, 'mariadb') || str_starts_with($u, 'mysql')) && ($pu === 'mariadb' || $pu === 'mysql'))) $unitMatches = true;
            if (!$unitMatches && ((str_starts_with($u, 'ssh') || str_starts_with($u, 'openssh')) && (str_starts_with($pu, 'ssh') || str_starts_with($pu, 'openssh')))) $unitMatches = true;
            if (!$unitMatches && (str_starts_with($u, 'redis') && str_starts_with($pu, 'redis'))) $unitMatches = true;
            if (!$unitMatches && ((str_starts_with($u, 'smbd') || str_starts_with($u, 'samba')) && (str_starts_with($pu, 'smbd') || str_starts_with($pu, 'samba')))) $unitMatches = true;
            if (!$unitMatches && (str_starts_with($u, 'avahi') && str_starts_with($pu, 'avahi'))) $unitMatches = true;

            if ($unitMatches) {
                $verStr = trim((string)($p['version'] ?? ''));
                // Only treat real numeric package versions as downgrade baselines (ignore config-mitigation labels like ssl_session_tickets_off, permit_tunnel_no, hardened, 127.0.0.1)
                if ($verStr !== '' && $verStr !== '127.0.0.1' && preg_match('/^[0-9]+(?::[0-9]+)?\.[0-9]/', $verStr)) {
                    $norm = cve_normalize_version($verStr);
                    if ($norm !== '' && preg_match('/^[0-9]/', $norm)) {
                        if ($highestRecordedVer === '' || cve_compare_versions($norm, $highestRecordedVer) > 0) {
                            $highestRecordedVer = $norm;
                        }
                    }
                }
            }
        }

        if ($highestRecordedVer !== '' && cve_compare_versions($instNorm, $highestRecordedVer) < 0) {
            return [
                'unit' => $unit,
                'installed_version' => $instNorm,
                'previous_version' => $highestRecordedVer,
                'is_downgraded' => true
            ];
        }

        return null;
    }
}

if (!function_exists('cve_service_dpkg_candidates')) {
    /**
     * Ordered list of dpkg packages that own a core OS / systemd-family unit.
     * Mirrors service_to_pkgs() in 02-manage-site.sh so scan and patch receipts agree.
     */
    function cve_service_dpkg_candidates(string $uBare): array {
        $uBare = strtolower($uBare);
        switch ($uBare) {
            case 'systemd-resolved':  return ['systemd-resolved', 'systemd'];
            case 'systemd-timesyncd': return ['systemd-timesyncd', 'systemd'];
            case 'systemd-udevd':     return ['udev', 'systemd'];
            case 'networkmanager':    return ['network-manager'];
            case 'wpa_supplicant':    return ['wpasupplicant'];
            case 'dbus':              return ['dbus'];
            case 'cron':              return ['cron'];
            case 'irqbalance':        return ['irqbalance'];
            case 'memcached':         return ['memcached'];
        }
        if (str_starts_with($uBare, 'systemd')) {
            return [$uBare, 'systemd'];
        }
        return [];
    }
}

if (!function_exists('cve_apt_candidate')) {
    /**
     * Cached `apt-cache policy <pkg>` Candidate lookup.
     * apt-cache is slow on a Pi (~0.2-1s per call) and the Services tab asks for the same
     * packages many times per render (per unit and per CVE entry). Results are memoised per
     * request and persisted to a small file cache that is invalidated automatically whenever
     * dpkg state changes (install/upgrade) or apt lists are refreshed (apt update).
     */
    function cve_apt_candidate(string $pkg): string {
        static $mem = null;
        static $dirty = false;
        static $file = null;
        $ttl = 900;

        if ($mem === null) {
            $mem = [];
            $file = sys_get_temp_dir() . '/wtc_apt_candidates.json';
            $cacheMtime = @filemtime($file) ?: 0;
            $stateMtime = max(
                (int)(@filemtime('/var/lib/dpkg/status') ?: 0),
                (int)(@filemtime('/var/lib/apt/lists') ?: 0),
                (int)(@filemtime('/var/cache/apt/pkgcache.bin') ?: 0)
            );
            if ($cacheMtime > 0 && $cacheMtime >= $stateMtime && (time() - $cacheMtime) < $ttl) {
                $d = json_decode((string)@file_get_contents($file), true);
                if (is_array($d)) $mem = $d;
            }
            register_shutdown_function(function () use (&$mem, &$dirty, &$file) {
                if ($dirty && $file) {
                    @file_put_contents($file, json_encode($mem), LOCK_EX);
                    @chmod($file, 0666);
                }
            });
        }

        if (array_key_exists($pkg, $mem)) {
            return (string)$mem[$pkg];
        }

        $cand = '';
        $out = @shell_exec("apt-cache policy " . escapeshellarg($pkg) . " 2>/dev/null");
        if ($out && preg_match('/Candidate:\s*([^\s]+)/', $out, $m)) {
            $c = trim($m[1]);
            if ($c !== '(none)' && $c !== '' && $c !== '0') {
                $cand = $c;
            }
        }
        $mem[$pkg] = $cand;
        $dirty = true;
        return $cand;
    }
}

if (!function_exists('resolve_service_candidate_version')) {
    /**
     * Resolves the candidate package version available in apt repositories.
     */
    function resolve_service_candidate_version(string $unit): string {
        $uBare = strtolower(preg_replace('/\.(service|socket|timer|path|target)$/', '', trim($unit)));
        $pkg = $uBare;
        $sysCandidates = cve_service_dpkg_candidates($uBare);
        if (!empty($sysCandidates)) {
            foreach ($sysCandidates as $cPkg) {
                $cand = cve_apt_candidate($cPkg);
                if ($cand !== '') {
                    return $cand;
                }
            }
            return '';
        }
        if (str_starts_with($uBare, 'php')) {
            if (preg_match('/php([0-9]+\.[0-9]+)/', $uBare, $m)) {
                $pkg = 'php' . $m[1] . '-fpm';
            } elseif (defined('PHP_MAJOR_VERSION') && defined('PHP_MINOR_VERSION')) {
                $pkg = 'php' . PHP_MAJOR_VERSION . '.' . PHP_MINOR_VERSION . '-fpm';
            } else {
                $pkg = 'php-fpm';
            }
        } elseif (str_starts_with($uBare, 'ssh')) {
            $pkg = 'openssh-server';
        } elseif (str_starts_with($uBare, 'avahi')) {
            $pkg = 'avahi-daemon';
        } elseif (str_starts_with($uBare, 'mariadb') || str_starts_with($uBare, 'mysql')) {
            $pkg = 'mariadb-server';
        } elseif (str_starts_with($uBare, 'redis')) {
            $pkg = 'redis-server';
        } elseif (str_starts_with($uBare, 'smbd') || str_starts_with($uBare, 'samba') || str_starts_with($uBare, 'nmbd')) {
            $pkg = 'samba';
        } elseif (in_array($uBare, ['nginx', 'vsftpd'], true)) {
            $pkg = $uBare;
        }

        return cve_apt_candidate($pkg);
    }
}

if (!function_exists('resolve_service_version')) {
    /**
     * Resolves the installed version of a service unit from dpkg-query or daemon binary.
     */
    function resolve_service_version(string $unit): string {
        // Memoised per request: the Services tab resolves each unit several times per render
        static $memo = [];
        $key = strtolower(trim($unit));
        if (array_key_exists($key, $memo)) {
            return $memo[$key];
        }
        return $memo[$key] = resolve_service_version_uncached($unit);
    }
}

if (!function_exists('resolve_service_version_uncached')) {
    function resolve_service_version_uncached(string $unit): string {
        $pin = service_pin_info($unit);
        if (is_array($pin) && !empty($pin['source_build']) && !empty($pin['version'])) {
            return (string)$pin['version'];
        }
        $u = strtolower(trim($unit));
        $uBare = preg_replace('/\.(service|socket|timer|path|target)$/', '', $u);

        $pkgMap = [
            'nginx' => 'nginx',
            'mariadb' => 'mariadb-server',
            'mysql' => 'mariadb-server',
            'ssh' => 'openssh-server',
            'sshd' => 'openssh-server',
            'smbd' => 'samba',
            'samba' => 'samba',
            'nmbd' => 'samba',
            'redis' => 'redis-server',
            'redis-server' => 'redis-server',
            'vsftpd' => 'vsftpd',
            'avahi-daemon' => 'avahi-daemon'
        ];

        $pkg = $pkgMap[$uBare] ?? '';
        if ($pkg === '') {
            if (str_starts_with($uBare, 'php')) {
                if (preg_match('/php([0-9]+\.[0-9]+)/', $uBare, $m)) {
                    $pkg = 'php' . $m[1] . '-fpm';
                } elseif (defined('PHP_MAJOR_VERSION') && defined('PHP_MINOR_VERSION')) {
                    $pkg = 'php' . PHP_MAJOR_VERSION . '.' . PHP_MINOR_VERSION . '-fpm';
                } else {
                    $pkg = 'php-fpm';
                }
            } elseif (str_starts_with($uBare, 'ssh')) {
                $pkg = 'openssh-server';
            } elseif (str_starts_with($uBare, 'avahi')) {
                $pkg = 'avahi-daemon';
            } elseif (str_starts_with($uBare, 'mariadb') || str_starts_with($uBare, 'mysql')) {
                $pkg = 'mariadb-server';
            } elseif (str_starts_with($uBare, 'redis')) {
                $pkg = 'redis-server';
            } elseif (str_starts_with($uBare, 'smbd') || str_starts_with($uBare, 'samba')) {
                $pkg = 'samba';
            }
        }

        // systemd-family / core OS units: use the same dpkg packages the patcher records
        // receipts against (see service_to_pkgs in 02-manage-site.sh). `systemctl --version`
        // only reports the upstream major (e.g. "259"), which always compares lower than the
        // recorded distro revision (e.g. "259.9-0ubuntu0.1") and causes false downgrade alerts.
        if ($pkg === '') {
            $candidates = cve_service_dpkg_candidates($uBare);
            foreach ($candidates as $cPkg) {
                $ver = @shell_exec("dpkg-query -W -f='\${Version}' " . escapeshellarg($cPkg) . " 2>/dev/null");
                if ($ver && trim($ver) !== '') {
                    return trim($ver);
                }
            }
        }

        if ($pkg !== '') {
            $ver = @shell_exec("dpkg-query -W -f='\${Version}' " . escapeshellarg($pkg) . " 2>/dev/null");
            if ((!$ver || trim($ver) === '') && $pkg === 'mariadb-server') {
                $ver = @shell_exec("dpkg-query -W -f='\${Version}' 'mysql-server' 2>/dev/null");
            }
            if ((!$ver || trim($ver) === '') && str_starts_with($pkg, 'php')) {
                $ver = @shell_exec("dpkg-query -W -f='\${Version}' 'php-common' 2>/dev/null");
            }
            if ($ver && trim($ver) !== '') {
                return trim($ver);
            }
        }

        if (str_starts_with($uBare, 'php')) {
            if (preg_match('/php([0-9]+\.[0-9]+)/', $uBare, $m)) {
                $cmd = 'php' . $m[1];
                $ver = @shell_exec("$cmd -r 'echo PHP_VERSION;' 2>/dev/null");
                if ($ver && trim($ver) !== '') return trim($ver);
            }
            if (defined('PHP_VERSION')) return PHP_VERSION;
        }

        if (str_starts_with($uBare, 'nginx')) {
            $ver = @shell_exec("nginx -v 2>&1 || /usr/sbin/nginx -v 2>&1");
            if ($ver && preg_match('/([0-9]+\.[0-9]+(?:\.[0-9]+)?)/', $ver, $m)) return $m[1];
        }

        if (str_starts_with($uBare, 'mariadb') || str_starts_with($uBare, 'mysql')) {
            $ver = @shell_exec("mariadb -V 2>&1 || /usr/bin/mariadb -V 2>&1 || mysqld -V 2>&1");
            if ($ver && preg_match('/(?:Distrib|Ver)\s+([0-9]+\.[0-9]+(?:\.[0-9]+)?)/i', $ver, $m)) return $m[1];
            if ($ver && preg_match('/([0-9]+\.[0-9]+(?:\.[0-9]+)?)/', $ver, $m)) return $m[1];
        }

        if (str_starts_with($uBare, 'ssh')) {
            $ver = @shell_exec("ssh -V 2>&1 || /usr/bin/ssh -V 2>&1");
            if ($ver && preg_match('/OpenSSH_([0-9]+[0-9.a-z]+)/i', $ver, $m)) return $m[1];
        }

        if (str_starts_with($uBare, 'redis')) {
            $ver = @shell_exec("redis-server -v 2>&1 || /usr/bin/redis-server -v 2>&1");
            if ($ver && preg_match('/v=([0-9]+\.[0-9]+(?:\.[0-9]+)?)/', $ver, $m)) return $m[1];
        }

        if (str_starts_with($uBare, 'smbd') || str_starts_with($uBare, 'samba')) {
            $ver = @shell_exec("smbd -V 2>&1 || /usr/sbin/smbd -V 2>&1");
            if ($ver && preg_match('/Version\s+([0-9]+\.[0-9]+(?:\.[0-9]+)?)/i', $ver, $m)) return $m[1];
        }

        if (str_starts_with($uBare, 'vsftpd')) {
            $ver = @shell_exec("vsftpd -v 2>&1 || /usr/sbin/vsftpd -v 2>&1");
            if ($ver && preg_match('/version\s+([0-9]+\.[0-9]+(?:\.[0-9]+)?)/i', $ver, $m)) return $m[1];
        }

        if (str_starts_with($uBare, 'avahi')) {
            $ver = @shell_exec("avahi-daemon -V 2>&1 || /usr/sbin/avahi-daemon -V 2>&1");
            if ($ver && preg_match('/([0-9]+\.[0-9]+(?:\.[0-9]+)?)/', $ver, $m)) return $m[1];
        }

        if (str_starts_with($uBare, 'wtc-')) {
            return '1.2.0';
        }

        if (str_starts_with($uBare, 'systemd') || in_array($uBare, ['cron', 'dbus'], true)) {
            $ver = @shell_exec("systemctl --version 2>&1 || /usr/bin/systemctl --version 2>&1");
            if ($ver && preg_match('/systemd\s+([0-9]+(?:\.[0-9]+)?)/i', $ver, $m)) return $m[1];
        }

        return '';
    }
}

if (!function_exists('audit_service_cves')) {
    /**
     * Audits a specific service unit by matching its installed version against the threat catalog.
     * Enforces active installed-version checking and anti-downgrade validation.
     */
    function audit_service_cves(string $unit, string $installedVer, array $activeIssues = [], bool $forceFresh = false): array {
        $u = strtolower($unit);
        $normVer = cve_normalize_version($installedVer);

        $catKey = 'system';
        if (str_starts_with($u, 'php')) $catKey = 'php';
        elseif (str_starts_with($u, 'nginx')) $catKey = 'nginx';
        elseif (str_starts_with($u, 'mariadb') || str_starts_with($u, 'mysql')) $catKey = 'mariadb';
        elseif (str_starts_with($u, 'ssh')) $catKey = 'ssh';
        elseif (str_starts_with($u, 'smbd') || str_starts_with($u, 'samba') || str_starts_with($u, 'nmbd')) $catKey = 'smbd';
        elseif (str_starts_with($u, 'redis')) $catKey = 'redis';
        elseif (str_starts_with($u, 'vsftpd')) $catKey = 'vsftpd';
        elseif (str_starts_with($u, 'avahi')) $catKey = 'avahi';
        elseif (str_starts_with($u, 'wtc-')) $catKey = 'wtc';

        $catalog = get_cve_threat_catalog($forceFresh, $forceFresh ? $catKey : null);

        $items = $catalog[$catKey] ?? [];
        $results = [];

        // 1. Anti-downgrade check against previously recorded patch versions
        $downgradeInfo = check_service_downgrade($unit, $normVer, $forceFresh);
        if ($downgradeInfo !== null) {
            $prevVer = $downgradeInfo['previous_version'];
            $results[] = [
                'id' => 'SEC-DOWNGRADE-' . strtoupper($catKey),
                'cvss' => 8.5,
                'severity' => 'high',
                'epss' => 0.0,
                'cisa_kev' => false,
                'title' => 'Service Downgrade Detected in ' . $unit,
                'desc' => 'Installed package release (' . $normVer . ') is lower than previously verified/patched release (' . $prevVer . '). Security updates from that release are missing.',
                'affected_ranges' => [['before' => $prevVer]],
                'fixed_version' => $prevVer . '+',
                'mitigation' => 'Upgrade ' . $unit . ' package to ' . $prevVer . ' or the latest distro repository version.',
                'status' => 'pending',
                'is_affected' => true,
                'patch_applied' => false,
                'installed_version' => $normVer,
                'is_downgraded' => true
            ];
        }

        // 2. Evaluate known CVE entries against installed version
        foreach ($items as $cve) {
            // Filter out CVEs from older branches that never applied to installed major.minor branch
            if (!is_cve_relevant_to_version($installedVer, $cve)) {
                continue;
            }

            $isAffected = false;
            $cveId = (string)($cve['id'] ?? '');
            $distroBackportFixed = false;

            // Check distro backport status from DB, active host condition, or affected version range
            if (wtc_is_distro_cve_fixed($installedVer, $cve)) {
                $isAffected = false;
                $distroBackportFixed = true;
            } elseif (!empty($cve['affected_ranges'])) {
                $matchedRange = null;
                $isAffected = version_in_affected_range($normVer, $cve['affected_ranges'], $matchedRange);
                if ($isAffected && !empty($matchedRange['before'])) {
                    $cve['fixed_version'] = $matchedRange['before'] . '+';
                }
            } elseif (in_array($cveId, array_column($activeIssues, 'id'), true)) {
                $isAffected = true;
            }

            // Check if service or CVE has an applied patch/hardening receipt
            $isPatched = is_cve_patched($unit, $cveId, $normVer, $cve, $forceFresh);

            if ($isAffected && !$isPatched) {
                $cve['status'] = 'pending';
                $cve['patch_applied'] = false;
                $cve['is_affected'] = true;
            } elseif ($isPatched) {
                $cve['status'] = 'hardened';
                $cve['patch_applied'] = true;
                $cve['is_affected'] = false;
                $cve['mitigation'] = ($cve['mitigation'] ?? '') . ' [Applied via 1-Click WTC Security Hardening]';
            } else {
                $cve['status'] = 'clean';
                $cve['patch_applied'] = false;
                $cve['is_affected'] = false;
                if ($distroBackportFixed) {
                    $cve['mitigation'] = ($cve['mitigation'] ?? '') . ' [Patched via OS security backport: ' . $installedVer . ']';
                } elseif (!empty($cve['affected_ranges'])) {
                    $cve['mitigation'] = ($cve['mitigation'] ?? '') . ' [Resolved in installed OS package release]';
                }
            }

            $cve['installed_version'] = $normVer;
            $results[] = $cve;
        }

        // 3. Check for official distro package upgrade available in apt repositories
        $candVer = resolve_service_candidate_version($unit);
        if ($candVer !== '' && $normVer !== '' && cve_compare_versions($normVer, $candVer) < 0) {
            $hasPendingPackageAdv = false;
            foreach ($results as $r) {
                if (!empty($r['is_affected'])) {
                    $hasPendingPackageAdv = true;
                    break;
                }
            }
            if (!$hasPendingPackageAdv) {
                $results[] = [
                    'id' => 'USN-PACKAGE-UPDATE',
                    'cvss' => 7.5,
                    'severity' => 'high',
                    'epss' => 0.0,
                    'cisa_kev' => false,
                    'title' => 'Security / Package Update Pending in ' . $unit,
                    'desc' => 'Installed package release (' . $normVer . ') is outdated. Current candidate in repository is ' . $candVer . '.',
                    'affected_ranges' => [['before' => $candVer]],
                    'fixed_version' => $candVer,
                    'mitigation' => 'Apply package update via apt-get or 1-click Services Monitor patch.',
                    'status' => 'pending',
                    'is_affected' => true,
                    'patch_applied' => false,
                    'installed_version' => $normVer
                ];
            }
        }

        return $results;
    }
}

if (!function_exists('fetch_cve_details')) {
    /**
     * Fetches live threat intelligence for a CVE ID from Google OSV, Shodan CVEDB, and FIRST EPSS.
     * Uses local filesystem cache with 24h TTL to ensure fast responses and offline resilience.
     */
    function fetch_cve_details(string $cveId): array {
        $cveId = strtoupper(trim($cveId));
        if (!preg_match('/^(CVE-[0-9]{4}-[0-9]{4,8}|SEC-[A-Z0-9_-]{2,12})$/', $cveId)) {
            return ['ok' => false, 'error' => 'Invalid CVE identifier format'];
        }

        // Cache directory in RAM disk or tmp
        $cacheDir = is_dir('/mnt/ramdisk') ? '/mnt/ramdisk/.cve_cache' : sys_get_temp_dir() . '/.cve_cache';
        if (!is_dir($cacheDir)) {
            @mkdir($cacheDir, 0755, true);
        }
        $cacheFile = $cacheDir . '/' . $cveId . '.json';

        // Check cache (24 hour TTL)
        if (file_exists($cacheFile)) {
            $mtime = filemtime($cacheFile);
            if ($mtime !== false && (time() - $mtime) < 86400) {
                $cached = @file_get_contents($cacheFile);
                if ($cached !== false) {
                    $decoded = json_decode($cached, true);
                    if (is_array($decoded)) {
                        $decoded['from_cache'] = true;
                        return $decoded;
                    }
                }
            }
        }

        // Default response payload
        $data = [
            'ok' => true,
            'cve_id' => $cveId,
            'summary' => 'Vulnerability advisory ' . $cveId,
            'cvss' => 0.0,
            'severity' => 'UNKNOWN',
            'epss' => 0.0,
            'percentile' => 0.0,
            'cisa_kev' => false,
            'affected_ranges' => [],
            'references' => [
                'cve_org' => 'https://www.cve.org/CVERecord?id=' . $cveId,
                'nvd' => 'https://nvd.nist.gov/vuln/detail/' . $cveId,
                'osv' => 'https://osv.dev/vulnerability/' . $cveId
            ],
            'sources_queried' => [],
            'updated_at' => date('c')
        ];

        // 1. Query FIRST EPSS API (Zero Auth, high speed)
        $epssUrl = 'https://api.first.org/data/v1/epss?cve=' . urlencode($cveId);
        $ctx = stream_context_create([
            'http' => [
                'timeout' => 2.5,
                'ignore_errors' => true,
                'user_agent' => 'WTC-PiLab/1.2'
            ]
        ]);
        $epssRaw = @file_get_contents($epssUrl, false, $ctx);
        if ($epssRaw !== false) {
            $epssJson = json_decode($epssRaw, true);
            if (!empty($epssJson['data'][0])) {
                $item = $epssJson['data'][0];
                $data['epss'] = (float)($item['epss'] ?? 0.0);
                $data['percentile'] = (float)($item['percentile'] ?? 0.0);
                $data['sources_queried'][] = 'FIRST EPSS';
            }
        }

        // 2. Query Google OSV API (Zero Auth, high speed JSON)
        $osvUrl = 'https://api.osv.dev/v1/vulns/' . urlencode($cveId);
        $osvRaw = @file_get_contents($osvUrl, false, $ctx);
        if ($osvRaw !== false) {
            $osvJson = json_decode($osvRaw, true);
            if (!empty($osvJson['id'])) {
                $data['summary'] = (string)($osvJson['summary'] ?? $osvJson['details'] ?? $data['summary']);
                if (!empty($osvJson['severity'][0]['score'])) {
                    // E.g. CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H
                    $data['cvss_vector'] = $osvJson['severity'][0]['score'];
                }
                $data['sources_queried'][] = 'Google OSV';
            }
        }

        // 3. Query Shodan CVEDB (Zero Auth, multi-source aggregator)
        $shodanUrl = 'https://cvedb.shodan.io/cve/' . urlencode($cveId);
        $shodanRaw = @file_get_contents($shodanUrl, false, $ctx);
        if ($shodanRaw !== false) {
            $shodanJson = json_decode($shodanRaw, true);
            if (!empty($shodanJson['cve_id'])) {
                if (!empty($shodanJson['cvss'])) {
                    $data['cvss'] = (float)$shodanJson['cvss'];
                }
                if (!empty($shodanJson['cisa_kev'])) {
                    $data['cisa_kev'] = (bool)$shodanJson['cisa_kev'];
                }
                if (!empty($shodanJson['summary']) && $data['summary'] === 'Vulnerability advisory ' . $cveId) {
                    $data['summary'] = (string)$shodanJson['summary'];
                }
                $data['sources_queried'][] = 'Shodan CVEDB';
            }
        }

        // Compute severity label from CVSS
        if ($data['cvss'] >= 9.0) {
            $data['severity'] = 'CRITICAL';
        } elseif ($data['cvss'] >= 7.0) {
            $data['severity'] = 'HIGH';
        } elseif ($data['cvss'] >= 4.0) {
            $data['severity'] = 'MEDIUM';
        } elseif ($data['cvss'] > 0.0) {
            $data['severity'] = 'LOW';
        }

        // Always enrich with local catalog metadata (affected ranges, fixed version, mitigation) if available
        $catalog = get_cve_threat_catalog();
        foreach ($catalog as $group => $cves) {
            foreach ($cves as $entry) {
                if (($entry['id'] ?? '') === $cveId) {
                    if (empty($data['affected_ranges']) && !empty($entry['affected_ranges'])) {
                        $data['affected_ranges'] = $entry['affected_ranges'];
                    }
                    if (empty($data['fixed_version']) && !empty($entry['fixed_version'])) {
                        $data['fixed_version'] = $entry['fixed_version'];
                    }
                    if (empty($data['mitigation']) && !empty($entry['mitigation'])) {
                        $data['mitigation'] = $entry['mitigation'];
                    }
                    if ($data['cvss'] <= 0.0 && !empty($entry['cvss'])) {
                        $data['cvss'] = (float)$entry['cvss'];
                        $data['severity'] = strtoupper((string)($entry['severity'] ?? 'HIGH'));
                    }
                    if (count($data['sources_queried']) === 0) {
                        $data['summary'] = $entry['desc'] ?? $entry['title'] ?? $data['summary'];
                        $data['epss'] = (float)($entry['epss'] ?? 0.0);
                        $data['cisa_kev'] = !empty($entry['cisa_kev']);
                        $data['sources_queried'][] = 'Local Threat Catalog';
                    }
                    break 2;
                }
            }
        }

        if (empty($data['sources_queried'])) {
            return ['ok' => false, 'error' => 'No live intelligence source (OSV, Shodan CVEDB, FIRST EPSS) returned data for ' . $cveId . '. Check internet connectivity or the CVE ID.'];
        }

        // Write cache
        @file_put_contents($cacheFile, json_encode($data, JSON_PRETTY_PRINT | JSON_INVALID_UTF8_SUBSTITUTE | JSON_PARTIAL_OUTPUT_ON_ERROR));
        $data['from_cache'] = false;
        return $data;
    }
}
