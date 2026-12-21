import { Briefcase, Users } from "lucide-react"

import { cn } from "@/lib/cn"
import { useHudConfig, useHudUpdate, useLocale } from "@/lib/hudState"

// Job and gang rows, each behind Config.hud.elements.job / .gang. A missing
// key counts as on, so configs written before the toggles existed still show both.
export function JobGang() {
    const t = useLocale()
    const update = useHudUpdate()
    const config = useHudConfig()
    const showJob = config.elements.job !== false
    const showGang = config.elements.gang !== false && !!update.gang

    if (!showJob && !showGang) return null

    return (
        <div className="hud-panel flex flex-col gap-1.5 rounded-2xl px-3.5 py-2.5 text-sm overlay-text">
            {showJob && (
                <div className="flex items-center gap-2.5 text-foreground">
                    <span className="icon-badge icon-badge-primary">
                        <Briefcase className="h-3.5 w-3.5" aria-hidden />
                    </span>
                    <span className="font-medium">{update.job.label}</span>
                    {/* Duty status as a colour dot rather than text: green = on
                        duty, red = off duty. Always rendered so the panel width
                        doesn't jump on a duty toggle. */}
                    <span
                        role="status"
                        aria-label={update.job.onDuty ? t("UI.onDuty") : t("UI.offDuty")}
                        title={update.job.onDuty ? t("UI.onDuty") : t("UI.offDuty")}
                        className={cn(
                            "ml-auto h-2 w-2 shrink-0 rounded-full",
                            update.job.onDuty
                                ? "bg-primary shadow-[0_0_6px_hsl(var(--primary)/60%)]"
                                : "bg-destructive shadow-[0_0_6px_hsl(var(--destructive)/60%)]",
                        )}
                    />
                </div>
            )}
            {showGang && update.gang && (
                <div className="flex items-center gap-2.5 text-muted-foreground">
                    <span className="icon-badge icon-badge-muted">
                        <Users className="h-3.5 w-3.5" aria-hidden />
                    </span>
                    <span>{update.gang.label}</span>
                </div>
            )}
        </div>
    )
}
