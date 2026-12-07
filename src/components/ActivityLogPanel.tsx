import React, { useEffect, useRef, useState } from 'react';
import { BakeryStore, ActivityLog, LogAction, LogModule } from '../models/BakeryStore';
import { manilaDay, peso } from '../lib/format';

interface ActivityLogPanelProps {
    store: BakeryStore;
    /** Which modules to show. Omit to show every module (with a module filter). */
    modules?: LogModule[];
    title?: string;
    className?: string;
}

type Range = 'today' | '7d' | '30d' | 'all';

const PAGE = 20;
const TZ = 'Asia/Manila';
const DAY_MS = 86_400_000;

export const MODULE_META: Record<LogModule, { label: string; icon: string }> = {
    sales: { label: 'Counter', icon: 'fa-cash-register' },
    production: { label: 'Production', icon: 'fa-mitten' },
    items: { label: 'Items Library', icon: 'fa-boxes' },
    inventory: { label: 'Inventory Sheet', icon: 'fa-clipboard-list' },
    discharge: { label: 'BO / Discharge', icon: 'fa-trash-alt' },
    shift: { label: 'Shift', icon: 'fa-clock' },
};

const ACTION_META: Record<LogAction, { icon: string; tone: string }> = {
    add: { icon: 'fa-plus', tone: 'bg-green-100 text-green-700' },
    sale: { icon: 'fa-receipt', tone: 'bg-green-100 text-green-700' },
    edit: { icon: 'fa-pen', tone: 'bg-amber-100 text-amber-800' },
    correct: { icon: 'fa-pen-to-square', tone: 'bg-orange-100 text-orange-700' },
    count: { icon: 'fa-hashtag', tone: 'bg-purple-100 text-purple-700' },
    delete: { icon: 'fa-trash', tone: 'bg-red-100 text-red-700' },
    reset: { icon: 'fa-rotate-left', tone: 'bg-red-100 text-red-700' },
    start: { icon: 'fa-play', tone: 'bg-blue-100 text-blue-700' },
    prefill: { icon: 'fa-wand-magic-sparkles', tone: 'bg-blue-100 text-blue-700' },
    end: { icon: 'fa-flag-checkered', tone: 'bg-stone-200 text-stone-700' },
    download: { icon: 'fa-download', tone: 'bg-sky-100 text-sky-700' },
};
const FALLBACK_ACTION = { icon: 'fa-circle-info', tone: 'bg-stone-100 text-stone-600' };

const RANGES: { key: Range; label: string }[] = [
    { key: 'today', label: 'Today' },
    { key: '7d', label: '7 days' },
    { key: '30d', label: '30 days' },
    { key: 'all', label: 'All' },
];

// ---- formatting (always Philippine time, like the rest of the app) ----
const dayStart = (ms: number) => new Date(`${manilaDay(ms)}T00:00:00+08:00`).getTime();
const fmtDate = (ms: number) => new Date(ms).toLocaleDateString('en-PH', { timeZone: TZ, month: 'short', day: 'numeric', year: 'numeric' });
const fmtTime = (ms: number) => new Date(ms).toLocaleTimeString('en-PH', { timeZone: TZ, hour: 'numeric', minute: '2-digit', second: '2-digit', hour12: true });
const fmtFull = (ms: number) => new Date(ms).toLocaleString('en-PH', {
    timeZone: TZ, weekday: 'long', month: 'long', day: 'numeric', year: 'numeric',
    hour: 'numeric', minute: '2-digit', second: '2-digit', hour12: true
});
const dayHeading = (ms: number, now: number) => {
    const day = manilaDay(ms);
    const label = new Date(ms).toLocaleDateString('en-PH', { timeZone: TZ, weekday: 'long', month: 'short', day: 'numeric', year: 'numeric' });
    if (day === manilaDay(now)) return `Today · ${label}`;
    if (day === manilaDay(now - DAY_MS)) return `Yesterday · ${label}`;
    return label;
};
const ago = (ms: number, now: number) => {
    const s = Math.round((now - ms) / 1000);
    if (s < 45) return 'just now';
    const m = Math.round(s / 60);
    if (m < 60) return `${m} min ago`;
    const h = Math.round(m / 60);
    if (h < 24) return `${h} hr${h === 1 ? '' : 's'} ago`;
    const d = Math.round(h / 24);
    return d < 7 ? `${d} day${d === 1 ? '' : 's'} ago` : '';
};
const who = (log: ActivityLog) => log.userDisplayName || log.username || 'Unknown user';

const sinceFor = (range: Range, now: number): number | undefined => {
    if (range === 'today') return dayStart(now);
    if (range === '7d') return dayStart(now) - 6 * DAY_MS;
    if (range === '30d') return dayStart(now) - 29 * DAY_MS;
    return undefined;
};

const errorText = (e: unknown): string => {
    const msg = e instanceof Error ? e.message : (e as { message?: string })?.message || 'Unknown error';
    if (/activity_logs/i.test(msg) && /(does not exist|schema cache|could not find)/i.test(msg)) {
        return 'The activity log is not set up in the database yet. Run section 7 of supabase_full_setup.sql in the Supabase SQL Editor.';
    }
    return msg;
};

/**
 * Small, expandable activity log for a module: who did what, with date and time.
 * Collapsed it shows just the latest entry; expanded it lists entries (newest first) with
 * search, a date range and per-entry details. Refreshes when this device logs something and
 * whenever the app re-syncs with the database (so other devices' actions show up too).
 */
export const ActivityLogPanel: React.FC<ActivityLogPanelProps> = ({ store, modules, title = 'Activity log', className = '' }) => {
    const [open, setOpen] = useState(false);
    const [logs, setLogs] = useState<ActivityLog[]>([]);
    const [loading, setLoading] = useState(true);
    const [error, setError] = useState<string | null>(null);
    const [hasMore, setHasMore] = useState(false);
    const [range, setRange] = useState<Range>('all');
    const [moduleFilter, setModuleFilter] = useState<LogModule | 'all'>('all');
    const [search, setSearch] = useState('');
    const [debouncedSearch, setDebouncedSearch] = useState('');
    const [openRow, setOpenRow] = useState<string | null>(null);
    const [now, setNow] = useState(() => Date.now());

    const allModules = !modules || modules.length === 0;
    const modulesKey = modules?.join(',') ?? '';
    const shownModules: LogModule[] | undefined = moduleFilter !== 'all' ? [moduleFilter] : modules;

    const requestRef = useRef(0);
    const countRef = useRef(PAGE);
    const lastQueryRef = useRef('');

    useEffect(() => {
        const t = setTimeout(() => setDebouncedSearch(search), 300);
        return () => clearTimeout(t);
    }, [search]);

    // Keep "5 min ago" labels moving while the list is open
    useEffect(() => {
        if (!open) return;
        const t = setInterval(() => setNow(Date.now()), 30_000);
        return () => clearInterval(t);
    }, [open]);

    const load = async (limit: number) => {
        const id = ++requestRef.current;
        setLoading(true);
        const at = Date.now();
        try {
            const rows = await store.fetchActivityLogs(open
                ? { modules: shownModules, since: sinceFor(range, at), search: debouncedSearch, limit }
                : { modules, limit: 1 }); // collapsed: only the latest entry
            if (id !== requestRef.current) return; // a newer request has started
            countRef.current = limit;
            setLogs(rows);
            setHasMore(open && rows.length === limit);
            setError(null);
            setNow(at);
        } catch (e) {
            if (id !== requestRef.current) return;
            console.error('Failed to load activity log:', e);
            setError(errorText(e));
        } finally {
            if (id === requestRef.current) setLoading(false);
        }
    };

    // (Re)load when opened/closed or a filter changes (back to the first page), and when this
    // device logs something or the app re-syncs (keeping however many entries are loaded).
    const queryKey = `${open}|${modulesKey}|${moduleFilter}|${range}|${debouncedSearch}`;
    useEffect(() => {
        const queryChanged = queryKey !== lastQueryRef.current;
        lastQueryRef.current = queryKey;
        if (queryChanged) setOpenRow(null);
        void load(queryChanged ? PAGE : Math.max(PAGE, countRef.current));
        // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [queryKey, store.logVersion, store.lastSyncedAt]);

    const latest = !open ? logs[0] : undefined;
    const filtered = range !== 'all' || moduleFilter !== 'all' || debouncedSearch.trim() !== '';

    // Group the list by day
    const groups: { day: string; heading: string; rows: ActivityLog[] }[] = [];
    if (open) {
        logs.forEach(log => {
            const day = manilaDay(log.createdAt);
            const last = groups[groups.length - 1];
            if (last && last.day === day) last.rows.push(log);
            else groups.push({ day, heading: dayHeading(log.createdAt, now), rows: [log] });
        });
    }

    return (
        <section className={`bg-white rounded-2xl border border-stone-200 shadow-sm overflow-hidden ${className}`}>
            {/* Header: always visible, toggles the list */}
            <button
                type="button"
                onClick={() => setOpen(o => !o)}
                aria-expanded={open}
                className="w-full flex items-center gap-3 px-4 py-3 text-left hover:bg-stone-50 active:bg-stone-50 transition"
            >
                <span className="w-9 h-9 rounded-xl bg-stone-100 text-stone-500 flex items-center justify-center flex-shrink-0">
                    <i className="fas fa-clock-rotate-left"></i>
                </span>
                <span className="min-w-0 flex-1">
                    <span className="flex items-center gap-2 text-sm font-bold text-stone-800">
                        {title}
                        {loading && <i className="fas fa-spinner fa-spin text-xs text-stone-300"></i>}
                    </span>
                    <span className="block text-xs text-stone-500 truncate">
                        {open
                            ? 'Who did what, with date and time. Tap an entry for details.'
                            : error
                                ? <span className="text-red-500">Couldn't load the log</span>
                                : latest
                                    ? <>Latest: <b className="font-semibold text-stone-700">{who(latest)}</b> · {latest.description} · {ago(latest.createdAt, Date.now()) || `${fmtDate(latest.createdAt)} ${fmtTime(latest.createdAt)}`}</>
                                    : loading ? 'Loading…' : 'No activity recorded yet'}
                    </span>
                </span>
                <span className="hidden sm:inline text-xs font-bold text-amber-700 flex-shrink-0">{open ? 'Hide' : 'Show log'}</span>
                <i className={`fas fa-chevron-down text-xs text-stone-400 transition-transform ${open ? 'rotate-180' : ''}`}></i>
            </button>

            {open && (
                <div className="border-t border-stone-100">
                    {/* Filters */}
                    <div className="p-3 sm:px-4 bg-stone-50/70 border-b border-stone-100 space-y-2">
                        <div className="flex gap-2">
                            <div className="relative flex-1 min-w-0">
                                <i className="fas fa-search absolute left-3 top-1/2 -translate-y-1/2 text-stone-400 text-sm"></i>
                                <input
                                    type="text"
                                    inputMode="search"
                                    value={search}
                                    onChange={e => setSearch(e.target.value)}
                                    placeholder="Search item, action or person…"
                                    className="w-full h-10 pl-9 pr-9 text-sm bg-white border border-stone-200 rounded-xl focus:outline-none focus:ring-2 focus:ring-amber-500/40 focus:border-amber-500"
                                />
                                {search && (
                                    <button
                                        type="button"
                                        onClick={() => setSearch('')}
                                        aria-label="Clear search"
                                        className="absolute right-1 top-1/2 -translate-y-1/2 w-8 h-8 rounded-full text-stone-400 hover:bg-stone-100 flex items-center justify-center"
                                    >
                                        <i className="fas fa-xmark text-sm"></i>
                                    </button>
                                )}
                            </div>
                            <button
                                type="button"
                                onClick={() => void load(Math.max(PAGE, countRef.current))}
                                disabled={loading}
                                aria-label="Refresh log"
                                title="Refresh log"
                                className="h-10 w-10 flex-shrink-0 rounded-xl bg-white border border-stone-200 text-stone-500 hover:bg-stone-100 active:scale-95 transition disabled:opacity-60 flex items-center justify-center"
                            >
                                <i className={`fas fa-rotate text-sm ${loading ? 'fa-spin' : ''}`}></i>
                            </button>
                        </div>
                        <div className="flex flex-wrap items-center gap-1.5">
                            {RANGES.map(r => (
                                <button
                                    key={r.key}
                                    type="button"
                                    onClick={() => setRange(r.key)}
                                    aria-pressed={range === r.key}
                                    className={`h-8 px-3 rounded-full text-xs font-bold transition active:scale-95 ${range === r.key ? 'bg-amber-800 text-white' : 'bg-white border border-stone-200 text-stone-600 hover:bg-stone-100'}`}
                                >
                                    {r.label}
                                </button>
                            ))}
                            {allModules && (
                                <select
                                    value={moduleFilter}
                                    onChange={e => setModuleFilter(e.target.value as LogModule | 'all')}
                                    aria-label="Filter by screen"
                                    className="h-8 ml-auto px-2 bg-white border border-stone-200 rounded-full text-xs font-bold text-stone-600 focus:outline-none focus:ring-2 focus:ring-amber-500/40"
                                >
                                    <option value="all">All screens</option>
                                    {(Object.keys(MODULE_META) as LogModule[]).map(m => (
                                        <option key={m} value={m}>{MODULE_META[m].label}</option>
                                    ))}
                                </select>
                            )}
                        </div>
                    </div>

                    {/* Entries */}
                    <div className="max-h-[28rem] overflow-y-auto">
                        {error ? (
                            <div className="p-6 text-center">
                                <i className="fas fa-triangle-exclamation text-2xl text-red-400 mb-2"></i>
                                <p className="text-sm text-red-600 max-w-md mx-auto">{error}</p>
                                <button
                                    type="button"
                                    onClick={() => void load(PAGE)}
                                    className="mt-3 h-9 px-4 rounded-xl bg-white border border-stone-200 text-sm font-bold text-stone-600 hover:bg-stone-100"
                                >
                                    Try again
                                </button>
                            </div>
                        ) : logs.length === 0 ? (
                            <div className="p-8 text-center text-stone-400">
                                <i className="fas fa-clock-rotate-left text-3xl mb-2 opacity-30"></i>
                                <p className="text-sm font-semibold text-stone-500">
                                    {loading ? 'Loading…' : filtered ? 'No entries match these filters' : 'No activity recorded yet'}
                                </p>
                                {!loading && !filtered && <p className="text-xs mt-1">Actions on this screen will be listed here.</p>}
                            </div>
                        ) : (
                            groups.map(g => (
                                <div key={g.day}>
                                    <p className="sticky top-0 z-10 px-4 py-1.5 bg-stone-100/95 backdrop-blur text-[11px] font-bold uppercase tracking-wider text-stone-500 border-y border-stone-200/70">
                                        {g.heading}
                                    </p>
                                    <ul className="divide-y divide-stone-100">
                                        {g.rows.map(log => (
                                            <LogRow
                                                key={log.id}
                                                log={log}
                                                now={now}
                                                showModule={allModules}
                                                expanded={openRow === log.id}
                                                onToggle={() => setOpenRow(r => (r === log.id ? null : log.id))}
                                            />
                                        ))}
                                    </ul>
                                </div>
                            ))
                        )}
                    </div>

                    {/* Footer */}
                    {!error && logs.length > 0 && (
                        <div className="px-4 py-2.5 border-t border-stone-100 flex items-center justify-between gap-3 text-xs text-stone-400">
                            <span>Showing {logs.length} entr{logs.length === 1 ? 'y' : 'ies'}</span>
                            {hasMore && (
                                <button
                                    type="button"
                                    onClick={() => void load(logs.length + PAGE)}
                                    disabled={loading}
                                    className="h-8 px-3 rounded-lg font-bold text-amber-700 hover:bg-amber-50 disabled:opacity-50"
                                >
                                    Load older entries
                                </button>
                            )}
                        </div>
                    )}
                </div>
            )}
        </section>
    );
};

// ---------- one entry ----------

const LogRow: React.FC<{ log: ActivityLog; now: number; showModule: boolean; expanded: boolean; onToggle: () => void }> = ({ log, now, showModule, expanded, onToggle }) => {
    const action = ACTION_META[log.action] ?? FALLBACK_ACTION;
    const module = MODULE_META[log.module];
    const rel = ago(log.createdAt, now);
    return (
        <li>
            <button
                type="button"
                onClick={onToggle}
                aria-expanded={expanded}
                className={`w-full flex items-start gap-3 px-4 py-3 text-left transition ${expanded ? 'bg-amber-50/60' : 'hover:bg-stone-50'}`}
            >
                <span className={`w-8 h-8 mt-0.5 rounded-full flex items-center justify-center flex-shrink-0 ${action.tone}`}>
                    <i className={`fas ${action.icon} text-xs`}></i>
                </span>
                <span className="min-w-0 flex-1">
                    <span className="block text-sm font-semibold text-stone-800 break-words">{log.description}</span>
                    <span className="mt-0.5 flex flex-wrap items-center gap-x-2 gap-y-0.5 text-xs text-stone-500">
                        <span className="font-semibold text-stone-600"><i className="fas fa-user text-[10px] mr-1 text-stone-400"></i>{who(log)}</span>
                        <span className="tabular-nums">{fmtDate(log.createdAt)} · {fmtTime(log.createdAt)}</span>
                        {showModule && module && (
                            <span className="inline-flex items-center gap-1 px-1.5 py-0.5 rounded bg-stone-100 text-[10px] font-bold uppercase tracking-wide text-stone-500">
                                <i className={`fas ${module.icon}`}></i>{module.label}
                            </span>
                        )}
                    </span>
                </span>
                {rel && <span className="hidden sm:block text-[11px] text-stone-400 whitespace-nowrap mt-0.5">{rel}</span>}
                <i className={`fas fa-chevron-down text-[10px] text-stone-300 mt-2 transition-transform ${expanded ? 'rotate-180' : ''}`}></i>
            </button>
            {expanded && <LogDetails log={log} />}
        </li>
    );
};

// ---------- details of one entry ----------

const str = (v: unknown): string | null => (typeof v === 'string' && v.trim() ? v : null);
const num = (v: unknown): number | null => (typeof v === 'number' && Number.isFinite(v) ? v : null);

const LogDetails: React.FC<{ log: ActivityLog }> = ({ log }) => {
    const d = log.details;
    const lines = Array.isArray(d.lines) ? (d.lines as { item?: string; quantity?: number; price?: number; amount?: number }[]) : null;
    const changes = Array.isArray(d.changes) ? (d.changes as { field?: string; item?: string; from?: unknown; to?: unknown }[]) : null;
    const entryTime = str(d.entryTime);

    const facts: [string, React.ReactNode][] = [
        ['Done by', <>{who(log)}{log.username && log.userDisplayName && <span className="text-stone-400"> (@{log.username})</span>}</>],
        ['When', fmtFull(log.createdAt)],
        ['Screen', MODULE_META[log.module]?.label ?? log.module],
    ];
    if (str(d.item) && !lines) facts.push(['Item', str(d.item)]);
    if (num(d.quantity) !== null && !lines) facts.push(['Quantity', num(d.quantity)]);
    if (num(d.from) !== null || num(d.to) !== null) facts.push(['Change', `${num(d.from) ?? '-'} → ${num(d.to) ?? '-'}`]);
    if (str(d.reason)) facts.push(['Reason', str(d.reason)]);
    if (str(d.notes)) facts.push(['Notes', str(d.notes)]);
    if (str(d.category) && !changes) facts.push(['Category', str(d.category)]);
    if (num(d.cost) !== null) facts.push(['Cost price', peso(num(d.cost)!)]);
    if (num(d.price) !== null && !lines) facts.push(['Selling price', peso(num(d.price)!)]);
    if (entryTime) facts.push(['Original entry', fmtFull(new Date(entryTime).getTime())]);
    if (num(d.total) !== null) facts.push(['Total', peso(num(d.total)!)]);
    if (num(d.received) !== null) facts.push(['Cash received', peso(num(d.received)!)]);
    if (num(d.change) !== null) facts.push(['Change given', peso(num(d.change)!)]);
    if (num(d.totalSales) !== null) facts.push(['Shift sales', peso(num(d.totalSales)!)]);
    if (num(d.totalSold) !== null) facts.push(['Units sold', num(d.totalSold)]);
    if (num(d.totalProduction) !== null) facts.push(['Units produced', num(d.totalProduction)]);
    if (num(d.totalBO) !== null) facts.push(['BO units', num(d.totalBO)]);
    if (num(d.beginningStock) !== null) facts.push(['Beginning stock', `${num(d.beginningStock)} units`]);
    if (num(d.notSaved)) facts.push(['Not saved', `${num(d.notSaved)} line(s) failed to save`]);

    return (
        <div className="px-4 pb-4 pl-[3.75rem] bg-amber-50/60 text-sm">
            <dl className="grid grid-cols-[auto_1fr] gap-x-4 gap-y-1">
                {facts.map(([label, value]) => (
                    <React.Fragment key={label}>
                        <dt className="text-xs font-bold uppercase tracking-wide text-stone-400 pt-0.5">{label}</dt>
                        <dd className="text-stone-700 break-words">{value}</dd>
                    </React.Fragment>
                ))}
            </dl>

            {lines && lines.length > 0 && (
                <table className="mt-3 w-full max-w-md text-xs bg-white rounded-lg border border-stone-200 overflow-hidden">
                    <thead className="bg-stone-50 text-stone-500 uppercase">
                        <tr>
                            <th className="px-3 py-1.5 text-left">Item</th>
                            <th className="px-3 py-1.5 text-right">Qty</th>
                            <th className="px-3 py-1.5 text-right">Price</th>
                            <th className="px-3 py-1.5 text-right">Amount</th>
                        </tr>
                    </thead>
                    <tbody className="divide-y divide-stone-100">
                        {lines.map((l, i) => (
                            <tr key={i}>
                                <td className="px-3 py-1.5 font-semibold text-stone-700">{l.item ?? '-'}</td>
                                <td className="px-3 py-1.5 text-right tabular-nums">{l.quantity ?? '-'}</td>
                                <td className="px-3 py-1.5 text-right tabular-nums">{num(l.price) !== null ? peso(l.price!) : '-'}</td>
                                <td className="px-3 py-1.5 text-right tabular-nums font-semibold">{num(l.amount) !== null ? peso(l.amount!) : '-'}</td>
                            </tr>
                        ))}
                    </tbody>
                </table>
            )}

            {changes && changes.length > 0 && (
                <ul className="mt-3 max-w-md bg-white rounded-lg border border-stone-200 divide-y divide-stone-100 text-xs">
                    {changes.map((c, i) => (
                        <li key={i} className="px-3 py-1.5 flex items-center justify-between gap-3">
                            <span className={`font-semibold text-stone-700 ${c.field ? 'capitalize' : ''}`}>{c.field ?? c.item ?? '-'}</span>
                            <span className="tabular-nums text-stone-600">
                                <span className="line-through decoration-stone-300">{String(c.from ?? '-')}</span>
                                <i className="fas fa-arrow-right mx-2 text-[10px] text-stone-400"></i>
                                <b className="text-stone-800">{String(c.to ?? '-')}</b>
                            </span>
                        </li>
                    ))}
                </ul>
            )}
        </div>
    );
};
