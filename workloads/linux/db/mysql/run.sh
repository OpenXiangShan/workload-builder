socket=/work/mysqld.sock
start_server() {
    mkdir -p /work/mysql
    mariadb-install-db --no-defaults --user=root --basedir=/usr --datadir=/work/mysql \
        --skip-test-db --skip-name-resolve --innodb-use-native-aio=0 >/work/init.log 2>&1
    server mariadbd /usr/sbin/mariadbd --no-defaults --user=root --basedir=/usr \
        --datadir=/work/mysql --tmpdir=/work/tmp --socket="$socket" \
        --pid-file=/work/mysqld.pid --bind-address=127.0.0.1 --port=3306 \
        --innodb-buffer-pool-size=256M --innodb-flush-log-at-trx-commit=2 \
        --innodb-use-native-aio=0 --performance-schema=OFF --skip-name-resolve \
        --skip-ssl --lc-messages-dir=/usr/share/mariadb \
        --character-sets-dir=/usr/share/mariadb/charsets >/work/server.log 2>&1 &
}
sql() {
    mariadb --no-defaults --skip-ssl --socket="$socket" -u root -e "$1"
}
create_database() {
    sql "CREATE DATABASE benchbase;
            CREATE USER 'admin'@'127.0.0.1' IDENTIFIED BY 'password';
            GRANT ALL PRIVILEGES ON benchbase.* TO 'admin'@'127.0.0.1';"
}
stop_server() {
    mariadb-admin --no-defaults --skip-ssl --socket="$socket" -u root shutdown
}
shutdown_message='Shutdown complete'
