//! Values of the interface as JSON, and back, by their WIT types: the same shapes every environment uses (see
//! `../wit/indium.wit`). Nothing here knows a function of the interface.

use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use serde_json::{Map, Number, Value};
use wasmtime::component::{Type, Val};

pub fn camel(kebab: &str) -> String {
    let mut out = String::with_capacity(kebab.len());
    let mut upper = false;
    for c in kebab.chars() {
        if c == '-' {
            upper = true;
        } else if std::mem::take(&mut upper) {
            out.extend(c.to_uppercase());
        } else {
            out.push(c);
        }
    }
    out
}

pub fn kebab(camel: &str) -> String {
    let mut out = String::with_capacity(camel.len() + 4);
    for c in camel.chars() {
        if c.is_ascii_uppercase() {
            out.push('-');
            out.push(c.to_ascii_lowercase());
        } else {
            out.push(c);
        }
    }
    out
}

/// `record any { json: string }`: a value of JSON as its text.
fn is_any(ty: &Type) -> bool {
    let Type::Record(record) = ty else { return false };
    let mut fields = record.fields();
    fields.len() == 1 && fields.next().is_some_and(|f| f.name == "json" && matches!(f.ty, Type::String))
}

/// Pairs with a text first are an object: the type of its values.
fn values_of_object(element: &Type) -> Option<Type> {
    let Type::Tuple(tuple) = element else { return None };
    let mut types = tuple.types();
    if types.len() != 2 || !matches!(types.next(), Some(Type::String)) {
        return None;
    }
    types.next()
}

fn number(value: f64) -> Value {
    Number::from_f64(value).map_or(Value::Null, Value::Number)
}

pub fn to_json(ty: &Type, val: &Val) -> Value {
    match (ty, val) {
        (_, Val::Bool(v)) => Value::Bool(*v),
        (_, Val::S8(v)) => Value::from(*v),
        (_, Val::U8(v)) => Value::from(*v),
        (_, Val::S16(v)) => Value::from(*v),
        (_, Val::U16(v)) => Value::from(*v),
        (_, Val::S32(v)) => Value::from(*v),
        (_, Val::U32(v)) => Value::from(*v),
        (_, Val::S64(v)) => Value::from(*v),
        (_, Val::U64(v)) => Value::from(*v),
        (_, Val::Float32(v)) => number(f64::from(*v)),
        (_, Val::Float64(v)) => number(*v),
        (_, Val::Char(v)) => Value::from(v.to_string()),
        (_, Val::String(v)) => Value::from(v.as_str()),
        (Type::List(list), Val::List(items)) => {
            let element = list.ty();
            if matches!(element, Type::U8) {
                let bytes: Vec<u8> = items.iter().map(|v| if let Val::U8(b) = v { *b } else { 0 }).collect();
                return Value::from(BASE64.encode(bytes));
            }
            if let Some(values) = values_of_object(&element) {
                let mut object = Map::new();
                for item in items {
                    if let Val::Tuple(pair) = item
                        && let [Val::String(name), value] = pair.as_slice()
                    {
                        object.insert(name.clone(), to_json(&values, value));
                    }
                }
                return Value::Object(object);
            }
            Value::Array(items.iter().map(|v| to_json(&element, v)).collect())
        }
        (Type::Tuple(tuple), Val::Tuple(items)) => Value::Array(tuple.types().zip(items).map(|(t, v)| to_json(&t, v)).collect()),
        (Type::Record(record), Val::Record(fields)) => {
            if is_any(ty) {
                let [(_, Val::String(text))] = fields.as_slice() else { return Value::Null };
                return serde_json::from_str(text).unwrap_or(Value::Null);
            }
            let mut object = Map::new();
            for (field, (_, value)) in record.fields().zip(fields) {
                if !matches!(value, Val::Option(None)) {
                    object.insert(camel(field.name), to_json(&field.ty, value));
                }
            }
            Value::Object(object)
        }
        (Type::Variant(variant), Val::Variant(name, payload)) => {
            let inner = variant.cases().find(|c| c.name == name.as_str()).and_then(|c| c.ty);
            match (inner, payload) {
                (Some(inner), Some(payload)) => Value::Object(Map::from_iter([(camel(name), to_json(&inner, payload))])),
                _ => Value::from(camel(name)),
            }
        }
        (_, Val::Enum(name)) => Value::from(camel(name)),
        (Type::Option(option), Val::Option(value)) => value.as_ref().map_or(Value::Null, |v| to_json(&option.ty(), v)),
        (_, Val::Flags(names)) => Value::Array(names.iter().map(|n| Value::from(camel(n))).collect()),
        _ => Value::Null,
    }
}

/// What the app says is taken as far as it goes: what is missing is empty.
pub fn from_json(ty: &Type, value: &Value) -> Val {
    let int = || value.as_i64().or_else(|| value.as_f64().map(|v| v as i64)).unwrap_or(0);
    let uint = || value.as_u64().or_else(|| value.as_f64().map(|v| v as u64)).unwrap_or(0);
    match ty {
        Type::Bool => Val::Bool(value.as_bool().unwrap_or(false)),
        Type::S8 => Val::S8(int() as i8),
        Type::U8 => Val::U8(uint() as u8),
        Type::S16 => Val::S16(int() as i16),
        Type::U16 => Val::U16(uint() as u16),
        Type::S32 => Val::S32(int() as i32),
        Type::U32 => Val::U32(uint() as u32),
        Type::S64 => Val::S64(int()),
        Type::U64 => Val::U64(uint()),
        Type::Float32 => Val::Float32(value.as_f64().unwrap_or(0.0) as f32),
        Type::Float64 => Val::Float64(value.as_f64().unwrap_or(0.0)),
        Type::Char => Val::Char(value.as_str().and_then(|s| s.chars().next()).unwrap_or('\0')),
        Type::String => Val::String(value.as_str().unwrap_or_default().into()),
        Type::List(list) => {
            let element = list.ty();
            if matches!(element, Type::U8) {
                let bytes = value.as_str().and_then(|s| BASE64.decode(s).ok()).unwrap_or_default();
                return Val::List(bytes.into_iter().map(Val::U8).collect());
            }
            match (value, values_of_object(&element)) {
                (Value::Object(object), Some(values)) => {
                    Val::List(object.iter().map(|(k, v)| Val::Tuple(vec![Val::String(k.clone()), from_json(&values, v)])).collect())
                }
                (Value::Array(items), _) => Val::List(items.iter().map(|v| from_json(&element, v)).collect()),
                _ => Val::List(vec![]),
            }
        }
        Type::Tuple(tuple) => Val::Tuple(tuple.types().enumerate().map(|(i, t)| from_json(&t, &value[i])).collect()),
        Type::Record(record) => {
            if is_any(ty) {
                return Val::Record(vec![("json".into(), Val::String(value.to_string()))]);
            }
            Val::Record(record.fields().map(|f| (f.name.to_string(), from_json(&f.ty, &value[camel(f.name)]))).collect())
        }
        Type::Variant(variant) => {
            let (name, payload) = match value {
                Value::Object(object) if object.len() == 1 => object.iter().next().map(|(k, v)| (kebab(k), v)).unwrap_or_default(),
                other => (kebab(other.as_str().unwrap_or_default()), &Value::Null),
            };
            let case = variant.cases().find(|c| c.name == name).or_else(|| variant.cases().next());
            case.map_or(Val::Bool(false), |c| Val::Variant(c.name.to_string(), c.ty.map(|t| Box::new(from_json(&t, payload)))))
        }
        Type::Enum(cases) => {
            let name = kebab(value.as_str().unwrap_or_default());
            let known = cases.names().find(|n| *n == name).or_else(|| cases.names().next());
            Val::Enum(known.unwrap_or_default().to_string())
        }
        Type::Option(option) => Val::Option((!value.is_null()).then(|| Box::new(from_json(&option.ty(), value)))),
        Type::Flags(flags) => {
            let given: Vec<String> = value.as_array().into_iter().flatten().filter_map(|v| v.as_str().map(kebab)).collect();
            Val::Flags(flags.names().filter(|n| given.iter().any(|g| g == n)).map(str::to_string).collect())
        }
        _ => Val::Bool(false),
    }
}

/// A type in words, for `describe`.
pub fn describe(ty: &Type) -> Value {
    let one = |name: &str, inner: Value| Value::Object(Map::from_iter([(name.to_string(), inner)]));
    match ty {
        Type::Bool => "bool".into(),
        Type::S8 | Type::U8 | Type::S16 | Type::U16 | Type::S32 | Type::U32 | Type::S64 | Type::U64 => "integer".into(),
        Type::Float32 | Type::Float64 => "number".into(),
        Type::Char | Type::String => "string".into(),
        Type::List(list) => {
            let element = list.ty();
            if matches!(element, Type::U8) {
                return "bytes".into();
            }
            match values_of_object(&element) {
                Some(values) => one("object", describe(&values)),
                None => one("list", describe(&element)),
            }
        }
        Type::Tuple(tuple) => one("tuple", Value::Array(tuple.types().map(|t| describe(&t)).collect())),
        Type::Record(record) => {
            if is_any(ty) {
                return "any".into();
            }
            one("record", Value::Object(record.fields().map(|f| (camel(f.name), describe(&f.ty))).collect()))
        }
        Type::Variant(variant) => one("variant", Value::Object(variant.cases().map(|c| (camel(c.name), c.ty.map_or(Value::Null, |t| describe(&t)))).collect())),
        Type::Enum(cases) => one("enum", Value::Array(cases.names().map(|n| camel(n).into()).collect())),
        Type::Option(option) => one("option", describe(&option.ty())),
        Type::Result(result) => one("result", result.ok().map_or(Value::Null, |t| describe(&t))),
        _ => "other".into(),
    }
}
