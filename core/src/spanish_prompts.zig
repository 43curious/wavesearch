//! Spanish queries for an English-only CLAP text encoder. A query with at
//! least one Spanish word becomes an English prompt: known sound terms are
//! translated, Spanish function words dropped and other words kept. Queries
//! without Spanish words are returned unchanged. Lexical search, stored audio
//! embeddings and the model identity are unaffected.
const std = @import("std");

const Entry = struct { []const u8, []const u8 };

/// Accent-free lowercase Spanish keys; two-word keys are matched first.
/// Words that are also common in English sound queries (mono, arena, auto,
/// interior...) are left out so they never trigger translation.
const terms = [_]Entry{
    // Animals.
    .{ "perro", "dog" },                     .{ "perros", "dogs" },               .{ "ladrido", "bark" },
    .{ "ladridos", "barking" },              .{ "ladrando", "barking" },          .{ "gato", "cat" },
    .{ "gatos", "cats" },                    .{ "maullido", "meow" },             .{ "maullando", "meowing" },
    .{ "pajaro", "bird" },                   .{ "pajaros", "birds" },             .{ "ave", "bird" },
    .{ "aves", "birds" },                    .{ "canto", "song" },                .{ "cantando", "singing" },
    .{ "trino", "chirp" },                   .{ "caballo", "horse" },             .{ "relincho", "neigh" },
    .{ "galope", "gallop" },                 .{ "vaca", "cow" },                  .{ "mugido", "moo" },
    .{ "cerdo", "pig" },
    .{ "gruñido", "grunt" },
    .{ "gallo", "rooster" },                 .{ "gallina", "hen" },               .{ "pollo", "chicken" },
    .{ "oveja", "sheep" },                   .{ "balido", "bleat" },              .{ "cabra", "goat" },
    .{ "pato", "duck" },                     .{ "rana", "frog" },                 .{ "croar", "croaking" },
    .{ "grillo", "cricket" },                .{ "insecto", "insect" },            .{ "abeja", "bee" },
    .{ "mosca", "fly" },                     .{ "zumbando", "buzzing" },          .{ "lobo", "wolf" },
    .{ "aullido", "howl" },                  .{ "leon", "lion" },                 .{ "rugido", "roar" },
    .{ "serpiente", "snake" },               .{ "buho", "owl" },                  .{ "cuervo", "crow" },
    .{ "gaviota", "seagull" },               .{ "delfin", "dolphin" },            .{ "ballena", "whale" },
    .{ "elefante", "elephant" },             .{ "oso", "bear" },                  .{ "raton", "mouse" },
    .{ "animal", "animal" },
    // Nature and weather.
                    .{ "lluvia", "rain" },               .{ "lloviendo", "raining" },
    .{ "llovizna", "drizzle" },              .{ "tormenta", "storm" },            .{ "trueno", "thunder" },
    .{ "truenos", "thunder" },               .{ "relampago", "lightning" },       .{ "viento", "wind" },
    .{ "ventoso", "windy" },                 .{ "mar", "sea" },                   .{ "oceano", "ocean" },
    .{ "ola", "wave" },                      .{ "olas", "waves" },                .{ "playa", "beach" },
    .{ "rio", "river" },                     .{ "arroyo", "stream" },             .{ "agua", "water" },
    .{ "cascada", "waterfall" },             .{ "goteo", "dripping" },            .{ "gota", "drop" },
    .{ "goteando", "dripping" },             .{ "fuego", "fire" },                .{ "hoguera", "bonfire" },
    .{ "chimenea", "fireplace" },            .{ "crepitar", "crackling" },        .{ "crepitando", "crackling" },
    .{ "crepitante", "crackling" },          .{ "chisporroteo", "crackling" },    .{ "hojas", "leaves" },
    .{ "bosque", "forest" },                 .{ "selva", "jungle" },              .{ "nieve", "snow" },
    .{ "hielo", "ice" },                     .{ "granizo", "hail" },              .{ "burbujas", "bubbles" },
    .{ "burbujeo", "bubbling" },
    // People.
                .{ "pasos", "footsteps" },           .{ "paso", "footstep" },
    .{ "caminando", "walking" },             .{ "andando", "walking" },           .{ "corriendo", "running" },
    .{ "respiracion", "breathing" },         .{ "respirando", "breathing" },      .{ "jadeo", "panting" },
    .{ "tos", "cough" },                     .{ "toser", "coughing" },            .{ "tosiendo", "coughing" },
    .{ "estornudo", "sneeze" },              .{ "estornudando", "sneezing" },     .{ "risa", "laughter" },
    .{ "riendo", "laughing" },               .{ "carcajada", "laughter" },        .{ "llanto", "crying" },
    .{ "llorando", "crying" },               .{ "bebe", "baby" },
    .{ "niño", "child" },
    .{ "niños", "children" },
    .{ "grito", "scream" },                  .{ "gritando", "screaming" },        .{ "susurro", "whisper" },
    .{ "susurrando", "whispering" },         .{ "voz", "voice" },                 .{ "voces", "voices" },
    .{ "hablando", "talking" },              .{ "conversacion", "conversation" }, .{ "multitud", "crowd" },
    .{ "gente", "people" },                  .{ "publico", "audience" },          .{ "aplausos", "applause" },
    .{ "aplaudiendo", "clapping" },          .{ "palmas", "clapping" },           .{ "ronquido", "snoring" },
    .{ "roncando", "snoring" },              .{ "bebiendo", "drinking" },         .{ "sorbo", "sip" },
    .{ "sorbiendo", "sipping" },             .{ "comiendo", "eating" },           .{ "masticando", "chewing" },
    .{ "mordisco", "bite" },                 .{ "cepillando", "brushing" },       .{ "cepillado", "brushing" },
    .{ "dientes", "teeth" },                 .{ "latido", "heartbeat" },          .{ "corazon", "heart" },
    .{ "silbido", "whistle" },               .{ "silbando", "whistling" },        .{ "eructo", "burp" },
    .{ "hipo", "hiccup" },                   .{ "beso", "kiss" },
    // Home and objects.
                    .{ "puerta", "door" },
    .{ "puertas", "doors" },                 .{ "portazo", "door slam" },         .{ "llamando", "knocking" },
    .{ "golpeando", "knocking" },            .{ "madera", "wood" },               .{ "ventana", "window" },
    .{ "cristal", "glass" },                 .{ "vidrio", "glass" },              .{ "roto", "broken" },
    .{ "rompiendo", "breaking" },            .{ "rotura", "breaking" },           .{ "reloj", "clock" },
    .{ "tictac", "ticking" },                .{ "alarma", "alarm" },              .{ "despertador", "alarm clock" },
    .{ "telefono", "phone" },                .{ "movil", "phone" },               .{ "timbre", "doorbell" },
    .{ "campana", "bell" },                  .{ "campanas", "bells" },            .{ "campanilla", "small bell" },
    .{ "llave", "key" },                     .{ "llaves", "keys" },               .{ "cerradura", "lock" },
    .{ "cajon", "drawer" },                  .{ "aspiradora", "vacuum cleaner" }, .{ "lavadora", "washing machine" },
    .{ "secador", "hair dryer" },            .{ "ducha", "shower" },              .{ "grifo", "faucet" },
    .{ "inodoro", "toilet" },                .{ "cisterna", "toilet flush" },     .{ "microondas", "microwave" },
    .{ "cocina", "kitchen" },                .{ "cocinando", "cooking" },         .{ "sarten", "pan" },
    .{ "friendo", "frying" },                .{ "hirviendo", "boiling" },         .{ "tetera", "kettle" },
    .{ "platos", "dishes" },                 .{ "cubiertos", "cutlery" },         .{ "teclado", "keyboard" },
    .{ "tecleando", "typing" },              .{ "escribiendo", "typing" },        .{ "clic", "click" },
    .{ "papel", "paper" },                   .{ "tijeras", "scissors" },          .{ "cremallera", "zipper" },
    .{ "botella", "bottle" },                .{ "lata", "can" },                  .{ "vaso", "glass" },
    .{ "ventilador", "fan" },                .{ "nevera", "fridge" },             .{ "frigorifico", "fridge" },
    .{ "mueble", "furniture" },              .{ "silla", "chair" },               .{ "mesa", "table" },
    .{ "cama", "bed" },                      .{ "juguete", "toy" },
    // City, vehicles and machines.
                  .{ "coche", "car" },
    .{ "coches", "cars" },                   .{ "carro", "car" },                 .{ "motor", "engine" },
    .{ "arranque", "engine start" },         .{ "motocicleta", "motorcycle" },    .{ "moto", "motorcycle" },
    .{ "camion", "truck" },                  .{ "autobus", "bus" },               .{ "tren", "train" },
    .{ "avion", "airplane" },                .{ "helicoptero", "helicopter" },    .{ "barco", "boat" },
    .{ "bicicleta", "bicycle" },             .{ "sirena", "siren" },              .{ "bocina", "horn" },
    .{ "claxon", "car horn" },               .{ "trafico", "traffic" },           .{ "calle", "street" },
    .{ "ciudad", "city" },                   .{ "obra", "construction" },         .{ "construccion", "construction" },
    .{ "taladro", "drill" },                 .{ "martillo", "hammer" },           .{ "martillazo", "hammering" },
    .{ "sierra", "saw" },                    .{ "motosierra", "chainsaw" },       .{ "cortacesped", "lawn mower" },
    .{ "maquina", "machine" },               .{ "metro", "subway" },              .{ "frenos", "brakes" },
    .{ "frenazo", "braking" },               .{ "derrape", "skid" },              .{ "choque", "crash" },
    .{ "disparo", "gunshot" },               .{ "disparos", "gunshots" },         .{ "pistola", "gun" },
    .{ "explosion", "explosion" },           .{ "petardo", "firecracker" },       .{ "motor de coche", "car engine" },
    .{ "fuegos artificiales", "fireworks" }, .{ "olas del", "waves" },            .{ "tic tac", "ticking" },
    .{ "llamar a", "knocking" },
    // Sound descriptions and materials.
                .{ "zumbido", "hum" },               .{ "chirrido", "squeak" },
    .{ "crujido", "creak" },                 .{ "crujiendo", "creaking" },        .{ "chasquido", "snap" },
    .{ "pitido", "beep" },                   .{ "golpe", "hit" },                 .{ "golpes", "hits" },
    .{ "impacto", "impact" },                .{ "estruendo", "rumble" },          .{ "murmullo", "murmur" },
    .{ "eco", "echo" },                      .{ "ruido", "noise" },               .{ "sonido", "sound" },
    .{ "sonidos", "sounds" },                .{ "musica", "music" },              .{ "metalico", "metallic" },
    .{ "plastico", "plastic" },              .{ "piedra", "stone" },              .{ "grava", "gravel" },
    .{ "barro", "mud" },                     .{ "fuerte", "loud" },               .{ "suave", "soft" },
    .{ "lejano", "distant" },                .{ "lejana", "distant" },            .{ "lejanas", "distant" },
    .{ "cercano", "close" },                 .{ "cercana", "close" },             .{ "cercanas", "close" },
    .{ "noche", "night" },                   .{ "rapido", "fast" },               .{ "lento", "slow" },
    .{ "grande", "large" },
    .{ "pequeño", "small" },
    .{ "agudo", "high pitched" },            .{ "ambiente", "ambience" },         .{ "ambientes", "ambience" },
    .{ "subida", "riser" },                  .{ "subidas", "riser" },             .{ "zumbidos", "hum" },
    .{ "aplauso", "applause" },              .{ "risas", "laughter" },            .{ "gritos", "screams" },
    .{ "sirenas", "sirens" },                .{ "trenes", "trains" },             .{ "llama", "flame" },
    .{ "llamas", "flames" },                 .{ "explosiones", "explosions" },    .{ "alarmas", "alarms" },
    .{ "impactos", "impacts" },
};

/// Spanish function words, dropped from translated prompts only.
const function_words = [_][]const u8{
    "de",  "del", "la",   "el",    "los", "las", "un",  "una", "unos", "unas", "y", "e",   "en",    "con",   "al",     "a",
    "que", "por", "para", "sobre", "se",  "su",  "sus", "muy", "lo",   "o",    "u", "sin", "entre", "desde", "contra",
};

const MAX_WORDS = 64;
const MAX_WORD_BYTES = 64;

/// Writes an English prompt for `query` into `out` and returns it, or returns
/// `query` itself when no Spanish word is recognized or the prompt would not fit.
pub fn prompt(query: []const u8, out: []u8) []const u8 {
    var words: [MAX_WORDS][]const u8 = undefined;
    var folded: [MAX_WORDS][MAX_WORD_BYTES]u8 = undefined;
    var keys: [MAX_WORDS][]const u8 = undefined;
    var count: usize = 0;
    // ASCII separators only: a byte of a multi-byte letter must never split a word.
    var it = std.mem.tokenizeAny(u8, query, " \t\r\n,.;:!?()\"'-/");
    while (it.next()) |token| {
        const word = trimInverted(token);
        if (word.len == 0) continue;
        if (count == MAX_WORDS or word.len > MAX_WORD_BYTES) return query;
        words[count] = word;
        keys[count] = fold(word, &folded[count]) orelse return query;
        count += 1;
    }
    var spanish = false;
    var len: usize = 0;
    var i: usize = 0;
    while (i < count) {
        var buffer: [3 * MAX_WORD_BYTES + 2]u8 = undefined;
        if (hasSpanishLetter(words[i])) spanish = true;
        const english, const used = blk: {
            if (i + 2 < count) {
                const triple = std.fmt.bufPrint(&buffer, "{s} {s} {s}", .{ keys[i], keys[i + 1], keys[i + 2] }) catch unreachable;
                if (lookup(triple)) |value| break :blk .{ value, @as(usize, 3) };
            }
            if (i + 1 < count) {
                const pair = std.fmt.bufPrint(&buffer, "{s} {s}", .{ keys[i], keys[i + 1] }) catch unreachable;
                if (lookup(pair)) |value| break :blk .{ value, @as(usize, 2) };
            }
            if (lookup(keys[i]) orelse singular(keys[i])) |value| break :blk .{ value, @as(usize, 1) };
            if (isFunctionWord(keys[i])) break :blk .{ "", @as(usize, 1) };
            break :blk .{ words[i], @as(usize, 1) };
        };
        if (english.len != 0 and english.ptr != words[i].ptr and !std.mem.eql(u8, english, keys[i])) spanish = true;
        i += used;
        if (english.len == 0) continue;
        if (len != 0) {
            if (len == out.len) return query;
            out[len] = ' ';
            len += 1;
        }
        if (len + english.len > out.len) return query;
        @memcpy(out[len..][0..english.len], english);
        len += english.len;
    }
    if (!spanish) return query;
    return if (len == 0) query else out[0..len];
}

/// Strips Spanish opening marks, which are multi-byte characters.
fn trimInverted(token: []const u8) []const u8 {
    var word = token;
    while (true) {
        if (std.mem.startsWith(u8, word, "¡") or std.mem.startsWith(u8, word, "¿")) {
            word = word[2..];
        } else if (std.mem.endsWith(u8, word, "¡") or std.mem.endsWith(u8, word, "¿")) {
            word = word[0 .. word.len - 2];
        } else return word;
    }
}

fn lookup(key: []const u8) ?[]const u8 {
    for (terms) |entry| if (std.mem.eql(u8, entry[0], key)) return entry[1];
    return null;
}

fn singular(key: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, key, "es") and key.len > 4) if (lookup(key[0 .. key.len - 2])) |value| return value;
    if (std.mem.endsWith(u8, key, "s") and key.len > 3) if (lookup(key[0 .. key.len - 1])) |value| return value;
    return null;
}

fn isFunctionWord(key: []const u8) bool {
    for (function_words) |word| if (std.mem.eql(u8, word, key)) return true;
    return false;
}

fn hasSpanishLetter(word: []const u8) bool {
    for ([_][]const u8{ "á", "é", "í", "ó", "ú", "ñ", "ü", "Á", "É", "Í", "Ó", "Ú", "Ñ", "Ü" }) |letter| {
        if (std.mem.indexOf(u8, word, letter) != null) return true;
    }
    return false;
}

/// ASCII lowercase with Spanish vowel accents and ü removed; ñ is kept.
/// Returns null for words that do not fit.
fn fold(word: []const u8, out: *[MAX_WORD_BYTES]u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < word.len) {
        if (n == out.len) return null;
        if (word[i] == 0xc3 and i + 1 < word.len) {
            const plain: ?u8 = switch (word[i + 1]) {
                0x81, 0xa1 => 'a',
                0x89, 0xa9 => 'e',
                0x8d, 0xad => 'i',
                0x93, 0xb3 => 'o',
                0x9a, 0xba, 0x9c, 0xbc => 'u',
                else => null,
            };
            if (plain) |letter| {
                out[n] = letter;
                n += 1;
                i += 2;
                continue;
            }
            if (word[i + 1] == 0x91 or word[i + 1] == 0xb1) {
                if (n + 2 > out.len) return null;
                out[n] = 0xc3;
                out[n + 1] = 0xb1;
                n += 2;
                i += 2;
                continue;
            }
        }
        out[n] = std.ascii.toLower(word[i]);
        n += 1;
        i += 1;
    }
    return out[0..n];
}

test "Spanish sound queries become English prompts and English queries stay unchanged" {
    var buffer: [256]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "perro ladrando", "dog barking" },
        .{ "motor de coche", "car engine" },
        .{ "Lluvia sobre el tejado", "rain tejado" },
        .{ "olas del mar", "waves sea" },
        .{ "fuegos artificiales lejanos", "fireworks distant" },
        .{ "Helicópteros", "helicopter" },
        .{ "tic tac de un reloj", "ticking clock" },
        .{ "niño llorando", "child crying" },
        .{ "whoosh con viento", "whoosh wind" },
        .{ "dog barking", "dog barking" },
        .{ "rain on a metal roof", "rain on a metal roof" },
        .{ "metal", "metal" },
        .{ "Kansas", "Kansas" },
        .{ "¡árbol cayendo en el bosque!", "árbol cayendo forest" },
        .{ "¿Lluvia?", "rain" },
        .{ "sirenas lejanas", "sirens distant" },
        .{ "aplauso y risas", "applause laughter" },
        .{ "explosiones con llamas", "explosions flames" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], prompt(case[0], &buffer));
    // A prompt that does not fit falls back to the original query.
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("perro ladrando", prompt("perro ladrando", &small));
}
