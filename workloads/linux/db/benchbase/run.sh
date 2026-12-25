cd /benchbase
sed -i "s|<terminals>.*</terminals>|<terminals>$clients</terminals>|" /db/benchbase.xml
benchbase() {
    client /usr/lib/jvm/java-21-openjdk-riscv64/bin/java \
        -XX:-UsePerfData -Xms128m -Xmx1024m "-XX:ActiveProcessorCount=$clients" \
        -XX:+UseSerialGC -XX:TieredStopAtLevel=1 -XX:-BackgroundCompilation \
        -Djava.net.preferIPv4Stack=true -Djava.io.tmpdir=/work/tmp -Duser.timezone=UTC \
        -cp 'benchbase.jar:lib/*' com.oltpbenchmark.DBWorkload \
        -b "${name#pg-}" -c /db/benchbase.xml "$@"
}
benchbase --create=true --load=true >/work/prepare.log 2>&1
echo "BENCHBASE_PREPARED case=$name"
benchbase --execute=true -d /work/results >/work/roi.log 2>&1
set -- /work/results/*.summary.json
[ "$#" = 1 ] && [ -s "$1" ] || exit 1
grep '^BENCHBASE_WARMUP_OK ' /work/roi.log
grep '^BENCHBASE_ROI_OK ' /work/roi.log
