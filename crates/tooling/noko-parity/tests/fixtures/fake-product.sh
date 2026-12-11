#!/bin/sh
case "$1" in
  env) /usr/bin/env ;;
  json) printf '{"field":"%s","other":"%s"}\n' "$2" "$3" ;;
  timeout) sleep 20 ;;
  daemon) printf "start\n" >> starts; printf ready > ready; trap 'exit 0' TERM INT; while :; do sleep 1; done ;;
  daemon-failure) printf ready > ready; trap 'exit 7' TERM INT; while :; do sleep 1; done ;;
  daemon-signaled) printf ready > ready; exec sleep 20 ;;
  daemon-bind) /usr/bin/python3 -c 'import socket,sys,time; s=socket.socket(); s.bind(("127.0.0.1",int(sys.argv[1]))); s.listen(); time.sleep(20)' "$2" ;;
  daemon-config) exec /usr/bin/python3 -c 'import pathlib,socket,time; config=pathlib.Path("sample.txt").read_text(); port=int(config.split("port=")[1].split()[0]); s=socket.socket(); s.bind(("127.0.0.1",port)); s.listen(); pathlib.Path("ready").write_text("ready"); time.sleep(20)' ;;
  daemon-race) exec /usr/bin/python3 -c '
import os,socket,sys,time
port=int(sys.argv[1]); marker=sys.argv[2]
if not os.path.exists(marker):
    with open(marker,"w") as f: f.write(str(port)+"\n")
    read_fd,write_fd=os.pipe()
    if os.fork()==0:
        os.close(read_fd)
        blocker=socket.socket(); blocker.bind(("127.0.0.1",port)); blocker.listen()
        os.write(write_fd,b"1"); os.close(write_fd); time.sleep(5); os._exit(0)
    os.close(write_fd); os.read(read_fd,1); os.close(read_fd)
else:
    with open(marker,"a") as f: f.write(str(port)+"\n")
s=socket.socket(); s.bind(("127.0.0.1",port)); s.listen(); time.sleep(20)
' "$2" "$3" ;;
  daemon-port) while :; do /usr/bin/nc -l "$2"; done ;;
  write) printf 'synthetic\n' > artifact.txt ;;
  trace) printf '%s\n' '{"request":"mock"}' >> "$NOKO_PARITY_MOCK_TRACE"; printf '%s\n' '{"executable":"shim"}' >> "$NOKO_PARITY_EXEC_LOG" ;;
  outbound) /usr/bin/curl -v --noproxy '*' --max-time 2 http://192.0.2.1:80/ ;;
  proxy) /usr/bin/curl --noproxy '' -x "$HTTP_PROXY" --max-time 2 "$2" ;;
  *) exit 2 ;;
esac
