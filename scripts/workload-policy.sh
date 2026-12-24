# CPU-list validation shared by explicitly configured scheduling paths.
workload_cpu_count() {
    printf '%s\n' "$1" | "$workload_bb" awk -v harts="${WORKLOAD_HARTS:?}" -v allowed="${WORKLOAD_CPUS:-}" -F, '
        BEGIN {
            if (allowed != "") {
                count=split(allowed,parts,",")
                for (i=1; i<=count; i++) {
                    if (parts[i] !~ /^[0-9]+(-[0-9]+)?$/) {bad=1; exit}
                    n=split(parts[i],a,"-"); last=n==2?a[2]:a[1]
                    if (a[1]+0 > last+0 || last+0 >= harts) {bad=1; exit}
                    for (j=a[1]+0; j<=last+0; j++) pool[j]=1
                }
            }
        }
        {for (i=1; i<=NF; i++) {
            if ($i !~ /^[0-9]+(-[0-9]+)?$/) {bad=1; exit}
            n=split($i,a,"-"); last=n==2?a[2]:a[1]
            if (a[1]+0 > last+0 || last+0 >= harts) {bad=1; exit}
            for (j=a[1]+0; j<=last+0; j++) {
                if (allowed != "" && !pool[j]) {bad=1; exit}
                s[j]=1
            }
        }}
        END {if (bad || NF==0) exit 2; for (j in s) c++; print c+0}'
}
