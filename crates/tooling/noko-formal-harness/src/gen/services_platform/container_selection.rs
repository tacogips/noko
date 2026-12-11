//! Inputs for registry selection on valid images and runner names.
use proptest::{prelude::*, strategy::BoxedStrategy};
use serde_json::{Value, json};

fn input(n: u32, scenario: u8) -> Value {
    let runtimes = ["docker", "podman", "appleContainer"];
    let runtime = runtimes[(n as usize) % runtimes.len()];
    let other = runtimes[((n as usize) + 1) % runtimes.len()];
    let target = json!({"runtime":{"kind":runtime,"fields":{}},"image":format!("image{n}"),"runnerPath":format!("runner{n}")});
    let mut selected = target.clone();
    let mut env = json!({"profile":null,"runtime":null,"image":null});
    let mut selection = json!({"kind":"default","fields":{}});
    let override_image = format!("override{n}");
    let override_runner = format!("/override-runner{n}");
    match scenario {
        0 => {}
        1 => selection = json!({"kind":"concrete","fields":{"target":target}}),
        2 => {
            selection = json!({"kind":"profile","fields":{"name":"p","overrides":{"image":null,"runnerPath":null}}})
        }
        3 => {
            selection = json!({"kind":"profile","fields":{"name":"p","overrides":{"image":override_image,"runnerPath":null}}});
            selected["image"] = json!(override_image);
        }
        4 => {
            selection = json!({"kind":"profile","fields":{"name":"p","overrides":{"image":null,"runnerPath":override_runner}}});
            selected["runnerPath"] = json!(override_runner);
        }
        5 => env["profile"] = json!("p"),
        6 => {
            env["profile"] = json!("p");
            env["runtime"] = json!({"kind":runtime,"fields":{}});
        }
        7 => {
            env["profile"] = json!("p");
            env["runtime"] = json!({"kind":other,"fields":{}});
        }
        8 => env["profile"] = json!("unknown"),
        9 => {
            env["image"] = json!(override_image);
            selected["image"] = json!(override_image);
        }
        10 => {
            env["runtime"] = json!({"kind":other,"fields":{}});
            env["image"] = json!(override_image);
            selected["runtime"] = env["runtime"].clone();
            selected["image"] = json!(override_image);
        }
        11 => env["runtime"] = json!({"kind":other,"fields":{}}),
        12 => {
            selection = json!({"kind":"profile","fields":{"name":"unknown","overrides":{"image":null,"runnerPath":null}}})
        }
        13 => selected["image"] = json!(override_image),
        14 => selected["runtime"] = json!({"kind":other,"fields":{}}),
        15 => selected["runnerPath"] = json!(override_runner),
        16 => env = Value::Null,
        17 => {
            env["profile"] = json!("p");
            env["image"] = json!(override_image);
            selected["image"] = json!(override_image);
        }
        _ => {}
    }
    let mut available = if scenario == 18 {
        vec![]
    } else {
        vec![selected]
    };
    let mut profiles = vec![json!({"name":"p","target":target})];
    let mut registered_default = json!({"kind":"profile","fields":{"name":"p"}});
    if scenario == 19 {
        registered_default = json!({"kind":"target","fields":{"target":target}});
    }
    if scenario == 20 {
        profiles.push(json!({"name":"q","target":target}));
        selection = json!({"kind":"profile","fields":{"name":"q","overrides":{"image":null,"runnerPath":null}}});
    }
    if scenario == 22 {
        profiles[0]["target"]["runnerPath"] = Value::Null;
        available.clear();
    }
    if scenario == 23 {
        profiles[0]["target"]["runnerPath"] = Value::Null;
    }
    if scenario == 21 {
        available.push(json!({"runtime":{"kind":other,"fields":{}},"image":format!("extra{n}"),"runnerPath":format!("extra-runner{n}")}));
    }
    json!({"registry":{"registeredDefault":registered_default,"profiles":profiles},"env":env,"selection":selection,"available":available})
}
pub fn boundaries(function: &str) -> Vec<Value> {
    if function == "resolve" {
        (0..24)
            .flat_map(|scenario| [input(0, scenario), input(u32::MAX, scenario)])
            .collect()
    } else {
        vec![]
    }
}
pub fn strategy(function: &str) -> Option<BoxedStrategy<Value>> {
    (function == "resolve").then(|| {
        (any::<u32>(), 0u8..24)
            .prop_map(|(n, scenario)| input(n, scenario))
            .boxed()
    })
}
pub fn exhaustive_domain_size(_: &str) -> Option<usize> {
    None
}
pub fn exhaustive_domain(_: &str) -> Option<Vec<Value>> {
    None
}
pub(crate) const GENERATOR: super::super::Generator = super::super::Generator {
    module: "Services.ContainerSelection",
    boundaries,
    strategy,
    exhaustive_domain_size,
    exhaustive_domain,
};
