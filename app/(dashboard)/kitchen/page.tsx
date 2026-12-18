"use client";

import { useCallback, useEffect, useMemo, useState } from "react";
import { Bar, BarChart, CartesianGrid, Cell, ReferenceLine, ResponsiveContainer, Tooltip, XAxis, YAxis } from "recharts";
import { ArrowDown, ArrowUp } from "@phosphor-icons/react";
import { Card, CardContent } from "@/components/ui/card";
import { Badge } from "@/components/ui/badge";
import { Skeleton } from "@/components/ui/skeleton";
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from "@/components/ui/table";
import { PageHeader } from "@/components/page-header";
import { cn, getApiUrl } from "@/lib/utils";

// Tiempos de cocina: de que entra la comanda a que el Pase la marca entregada.
// Todo lo calcula el api-server (GET /api/kitchen/metrics, lib/kitchenMetrics.ts),
// el mismo endpoint que la tab "Cocina" del iPad del Pase: los dos nunca difieren.

type Station = "all" | "food" | "beverages";
type StationThresholds = { attention: number; warning: number; late: number };
type Metrics = {
  from: string;
  to: string;
  thresholds: { food: StationThresholds; beverage: StationThresholds };
  summary: {
    rounds: number;
    items: number;
    avgSeconds: number | null;
    p90Seconds: number | null;
    onTimePct: number | null;
    previousAvgSeconds: number | null;
    slowest: { name: string; avgSeconds: number; count: number } | null;
  };
  byHour: { hour: number; avgSeconds: number; rounds: number }[];
  byDay: { day: string; avgSeconds: number | null; rounds: number }[];
  byProduct: { name: string; station: "food" | "beverages"; count: number; avgSeconds: number; p90Seconds: number; latePct: number }[];
};

const RANGES = [
  { key: "today", label: "Hoy", days: 1 },
  { key: "week", label: "7 días", days: 7 },
  { key: "month", label: "30 días", days: 30 },
] as const;
type RangeKey = (typeof RANGES)[number]["key"];

const STATIONS: { key: Station; label: string }[] = [
  { key: "all", label: "Todo" },
  { key: "food", label: "Alimentos" },
  { key: "beverages", label: "Bebidas" },
];

const TZ = "America/Mexico_City";
// Naranja de "fuera de tiempo": mismo tono validado que los detractores de Encuestas.
const LATE = "#e0712f";

/** Hoy en CDMX ("2026-12-18"), sin depender de la zona del navegador. */
function todayCdmx(): string {
  return new Intl.DateTimeFormat("en-CA", { timeZone: TZ }).format(new Date());
}

function shiftDay(day: string, delta: number): string {
  return new Date(Date.parse(`${day}T12:00:00Z`) + delta * 86400000).toISOString().slice(0, 10);
}

/** 522 → "8:42". */
function mmss(seconds: number | null | undefined): string {
  if (seconds == null) return "—";
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
}

function dayLabel(day: string, long = false): string {
  return new Intl.DateTimeFormat("es-MX", {
    timeZone: "UTC",
    weekday: long ? "long" : "short",
    day: "numeric",
    ...(long ? { month: "long" } : {}),
  }).format(new Date(`${day}T12:00:00Z`));
}

/** "19 nov". */
function shortDay(day: string): string {
  return new Intl.DateTimeFormat("es-MX", { timeZone: "UTC", day: "numeric", month: "short" })
    .format(new Date(`${day}T12:00:00Z`))
    .replace(".", "");
}

export default function KitchenPage() {
  const [range, setRange] = useState<RangeKey>("week");
  const [station, setStation] = useState<Station>("all");
  const [metrics, setMetrics] = useState<Metrics | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(false);

  const bounds = useMemo(() => {
    const to = todayCdmx();
    const days = RANGES.find((r) => r.key === range)!.days;
    return { from: shiftDay(to, -(days - 1)), to };
  }, [range]);

  const load = useCallback(async () => {
    setLoading(true);
    setError(false);
    try {
      const qs = new URLSearchParams({ from: bounds.from, to: bounds.to, station });
      const res = await fetch(`${getApiUrl()}/api/kitchen/metrics?${qs}`, { cache: "no-store" });
      if (!res.ok) throw new Error(String(res.status));
      setMetrics(await res.json());
    } catch {
      setError(true);
    } finally {
      setLoading(false);
    }
  }, [bounds, station]);

  useEffect(() => {
    load();
  }, [load]);

  // Umbral rojo de la estación vista (con "Todo", el de alimentos: es el que manda en una ronda mixta).
  const late = metrics ? (station === "beverages" ? metrics.thresholds.beverage.late : metrics.thresholds.food.late) : 600;
  const s = metrics?.summary;
  const minCount = range === "today" ? 2 : 5;
  const products = (metrics?.byProduct ?? []).filter((p) => p.count >= minCount);

  const chart = useMemo(() => {
    if (!metrics) return [];
    if (range === "today") {
      return metrics.byHour.map((h) => ({ label: `${h.hour}:00`, long: `${h.hour}:00 – ${h.hour + 1}:00`, seconds: h.avgSeconds, rounds: h.rounds }));
    }
    return metrics.byDay.map((d) => ({ label: dayLabel(d.day), long: dayLabel(d.day, true), seconds: d.avgSeconds, rounds: d.rounds }));
  }, [metrics, range]);

  // Eje en minutos redondos (cada 2 o 5 min) y siempre arriba de la línea roja.
  const yTicks = useMemo(() => {
    const maxSeconds = Math.max(late, ...chart.map((d) => d.seconds ?? 0));
    const step = maxSeconds > 20 * 60 ? 5 : 2;
    const top = Math.ceil((maxSeconds * 1.05) / 60 / step) * step;
    return Array.from({ length: top / step + 1 }, (_, i) => i * step * 60);
  }, [chart, late]);

  const delta = s?.avgSeconds != null && s.previousAvgSeconds != null ? s.avgSeconds - s.previousAvgSeconds : null;
  const periodWord = range === "today" ? "ayer" : "el periodo anterior";

  return (
    <div className="space-y-6" style={{ "--late": LATE } as React.CSSProperties}>
      <PageHeader
        title="Cocina"
        description={
          <>
            De la comanda a la entrega en el Pase ·{" "}
            {range === "today" ? dayLabel(bounds.to, true) : `${shortDay(bounds.from)} – ${shortDay(bounds.to)}`}
          </>
        }
        actions={
          <>
            <Segmented options={RANGES.map((r) => ({ key: r.key, label: r.label }))} value={range} onChange={(k) => setRange(k as RangeKey)} />
            <Segmented options={STATIONS} value={station} onChange={(k) => setStation(k as Station)} />
          </>
        }
      />

      {error ? (
        <Card>
          <CardContent className="py-12 text-center text-sm text-muted-foreground">
            No se pudieron cargar los tiempos de cocina.{" "}
            <button onClick={load} className="font-medium text-foreground underline underline-offset-4">
              Reintentar
            </button>
          </CardContent>
        </Card>
      ) : !loading && s && s.rounds === 0 ? (
        <Card>
          <CardContent className="flex flex-col items-center gap-2 py-16 text-center">
            <p className="font-medium">Todavía no hay entregas marcadas en este periodo</p>
            <p className="max-w-md text-sm text-muted-foreground">
              Los tiempos salen de lo que el Pase marca como entregado. Se empezaron a guardar el 18 de diciembre de 2026.
            </p>
          </CardContent>
        </Card>
      ) : (
        <>
          <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
            <StatCard
              label="Tiempo promedio por ronda"
              value={mmss(s?.avgSeconds)}
              loading={loading}
              hint={
                delta == null ? undefined : Math.abs(delta) < 15 ? (
                  `Igual que ${periodWord}`
                ) : (
                  <span className={cn("inline-flex items-center gap-1", delta < 0 ? "text-emerald-600 dark:text-emerald-400" : "text-[color:var(--late)]")}>
                    {delta < 0 ? <ArrowDown className="size-3" weight="bold" /> : <ArrowUp className="size-3" weight="bold" />}
                    {mmss(Math.abs(delta))} vs. {periodWord} ({mmss(s?.previousAvgSeconds)})
                  </span>
                )
              }
            />
            <StatCard
              label="Rondas entregadas"
              value={s ? s.rounds.toLocaleString("es-MX") : "—"}
              loading={loading}
              hint={s ? `${s.items.toLocaleString("es-MX")} platillos` : undefined}
            />
            <StatCard
              label="A tiempo"
              value={s?.onTimePct != null ? `${s.onTimePct}%` : "—"}
              loading={loading}
              progress={s?.onTimePct ?? null}
              hint={`Menos de ${Math.round(late / 60)} min${station === "all" ? " (alimentos)" : ""}`}
            />
            <StatCard
              label="Más lento"
              value={mmss(s?.slowest?.avgSeconds)}
              loading={loading}
              hint={s?.slowest ? `${s.slowest.name} · ${s.slowest.count} entregas` : "Pocas entregas todavía"}
            />
          </div>

          <Card className="min-w-0">
            <CardContent>
              <p className="mb-4 text-sm font-medium">
                {range === "today" ? "Tiempo promedio por hora" : "Tiempo promedio por día"}
                <span className="ml-1.5 text-xs font-normal text-muted-foreground">
                  línea punteada: {Math.round(late / 60)} min, fuera de tiempo
                </span>
              </p>
              <div className="h-64">
                {loading ? (
                  <Skeleton className="size-full" />
                ) : (
                  <ResponsiveContainer width="100%" height="100%">
                    <BarChart data={chart} margin={{ top: 8, right: 8, left: -12, bottom: 0 }}>
                      <CartesianGrid vertical={false} stroke="var(--border)" strokeDasharray="3 3" />
                      <XAxis dataKey="label" tickLine={false} axisLine={false} tick={{ fill: "var(--muted-foreground)", fontSize: 12 }} minTickGap={8} />
                      <YAxis
                        tickLine={false}
                        axisLine={false}
                        width={64}
                        tickFormatter={(v: number) => `${Math.round(v / 60)} min`}
                        tick={{ fill: "var(--muted-foreground)", fontSize: 12 }}
                        ticks={yTicks}
                        domain={[0, yTicks[yTicks.length - 1]]}
                      />
                      <Tooltip
                        cursor={{ fill: "var(--muted)", opacity: 0.5 }}
                        content={({ active, payload }) => {
                          if (!active || !payload?.length) return null;
                          const p = payload[0].payload as (typeof chart)[number];
                          return (
                            <div className="rounded-lg border bg-popover px-3 py-2 text-sm shadow-md">
                              <p className="text-xs capitalize text-muted-foreground">{p.long}</p>
                              <p className="font-semibold tabular-nums">{p.seconds == null ? "Sin entregas" : `${mmss(p.seconds)} min`}</p>
                              {p.rounds > 0 && (
                                <p className="text-xs text-muted-foreground tabular-nums">
                                  {p.rounds} ronda{p.rounds === 1 ? "" : "s"}
                                </p>
                              )}
                            </div>
                          );
                        }}
                      />
                      <ReferenceLine y={late} stroke={LATE} strokeDasharray="5 4" strokeWidth={1.5} />
                      <Bar dataKey="seconds" radius={[6, 6, 2, 2]} maxBarSize={48}>
                        {chart.map((d, i) => (
                          <Cell key={i} fill={d.seconds != null && d.seconds > late ? LATE : "var(--primary)"} />
                        ))}
                      </Bar>
                    </BarChart>
                  </ResponsiveContainer>
                )}
              </div>
            </CardContent>
          </Card>

          <Card className="gap-0 overflow-hidden py-0">
            <CardContent className="p-0">
              <div className="px-6 pt-5 pb-3">
                <p className="text-sm font-medium">Por platillo</p>
                <p className="text-xs text-muted-foreground">
                  Del más lento al más rápido, con al menos {minCount} entregas. &quot;9 de 10&quot; = el 90% sale en menos de ese tiempo.
                </p>
              </div>
              {loading ? (
                <div className="space-y-2 px-6 pb-6">
                  {Array.from({ length: 5 }).map((_, i) => (
                    <Skeleton key={i} className="h-9 w-full" />
                  ))}
                </div>
              ) : products.length === 0 ? (
                <p className="px-6 pb-6 text-sm text-muted-foreground">Todavía hay pocas entregas por platillo en este periodo.</p>
              ) : (
                <Table>
                  <TableHeader>
                    <TableRow>
                      <TableHead className="pl-6">Platillo</TableHead>
                      <TableHead>Estación</TableHead>
                      <TableHead className="text-right">Entregas</TableHead>
                      <TableHead className="text-right">Promedio</TableHead>
                      <TableHead className="text-right">9 de 10</TableHead>
                      <TableHead className="pr-6 text-right">Fuera de tiempo</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {products.map((p) => {
                      const limit = p.station === "beverages" ? metrics!.thresholds.beverage.late : metrics!.thresholds.food.late;
                      return (
                        <TableRow key={p.name}>
                          <TableCell className="pl-6 font-medium">{p.name}</TableCell>
                          <TableCell>
                            <Badge variant="secondary">{p.station === "beverages" ? "Bebidas" : "Alimentos"}</Badge>
                          </TableCell>
                          <TableCell className="text-right tabular-nums">{p.count}</TableCell>
                          <TableCell className={cn("text-right font-medium tabular-nums", p.avgSeconds > limit && "text-[color:var(--late)]")}>
                            {mmss(p.avgSeconds)}
                          </TableCell>
                          <TableCell className="text-right tabular-nums text-muted-foreground">{mmss(p.p90Seconds)}</TableCell>
                          <TableCell className="pr-6 text-right tabular-nums">{p.latePct}%</TableCell>
                        </TableRow>
                      );
                    })}
                  </TableBody>
                </Table>
              )}
            </CardContent>
          </Card>
        </>
      )}
    </div>
  );
}

function Segmented<K extends string>({ options, value, onChange }: { options: readonly { key: K; label: string }[]; value: K; onChange: (k: K) => void }) {
  return (
    <div className="inline-flex max-w-full overflow-x-auto rounded-lg border bg-muted/40 p-1">
      {options.map((o) => (
        <button
          key={o.key}
          onClick={() => onChange(o.key)}
          aria-pressed={value === o.key}
          className={cn(
            "shrink-0 rounded-md px-3 py-1.5 text-sm font-medium transition-colors",
            value === o.key ? "bg-background text-foreground shadow-sm" : "text-muted-foreground hover:text-foreground"
          )}
        >
          {o.label}
        </button>
      ))}
    </div>
  );
}

function StatCard({
  label,
  value,
  hint,
  progress,
  loading,
}: {
  label: string;
  value: string;
  hint?: React.ReactNode;
  progress?: number | null;
  loading: boolean;
}) {
  return (
    <Card className="gap-0 py-5">
      <CardContent className="space-y-1.5">
        <p className="text-sm text-muted-foreground">{label}</p>
        {loading ? <Skeleton className="h-8 w-20" /> : <p className="text-2xl font-semibold tabular-nums">{value}</p>}
        {progress != null && !loading && (
          <div className="h-1.5 overflow-hidden rounded-full bg-muted">
            <div className="h-full rounded-full bg-primary transition-[width] duration-700 ease-out" style={{ width: `${progress}%` }} />
          </div>
        )}
        {hint && !loading && <p className="truncate text-xs text-muted-foreground">{hint}</p>}
      </CardContent>
    </Card>
  );
}
