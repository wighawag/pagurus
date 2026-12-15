//! The node as a binary, for benches and for driving it from outside an app.
//!
//!   pagurus-evm-node --port 8545 --data ./data [--static ../web/dist] [--token T] [--origin URL]...
//!
//! Without --token and --origin it accepts any local client (a bench).

fn main() {
    let mut port = 8545u16;
    let mut data = std::path::PathBuf::from("./data");
    let mut stat = None;
    let mut auth = pagurus_evm_node::server::Auth::default();
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "--port" => port = args.next().unwrap().parse().unwrap(),
            "--data" => data = args.next().unwrap().into(),
            "--static" => stat = Some(args.next().unwrap().into()),
            "--token" => auth.token = args.next().unwrap(),
            "--origin" => auth.origins.push(args.next().unwrap()),
            _ => {
                eprintln!("usage: pagurus-evm-node --port N --data DIR [--static DIR] [--token T] [--origin URL]...");
                std::process::exit(2);
            }
        }
    }
    let r = pagurus_evm_node::server::start(port, data, stat, auth).unwrap_or_else(|e| {
        eprintln!("{e}");
        std::process::exit(1);
    });
    println!("pagurus-evm-node listening on http://127.0.0.1:{}", r.port);
    loop {
        std::thread::park();
    }
}
