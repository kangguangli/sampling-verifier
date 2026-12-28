import Encode
import Observe
import Selection
import Lean.Data.Json

open SamplingSearch Model

def usage : String :=
  "samplecheck solve|control SIZE TILE BITS BUDGET OUT [TIMEOUT_MS [SEED]]\n" ++
  "samplecheck support SIZE TILE BITS OUT\n" ++
  "samplecheck replay TILE BITS BUDGET K W0 W1 ...\n" ++
  "samplecheck check INPUT.tsv OBSERVED.tsv BUDGET\n" ++
  "samplecheck topk SIZE K OUT | topp SIZE OUT | minp SIZE M_NUM OUT\n" ++
  "samplecheck gumbel RATIO FLOOR_DEN OUT\n" ++
  "BITS is the denominator exponent (24..40). BUDGET is in 24-bit grid points."

def number (s : String) : IO Nat := do
  let some n := s.toNat? | throw (IO.userError "expected a nonnegative integer")
  return n

def domain (size tile bits budget : Nat) : IO Domain := do
  let c : Domain := ⟨size, tile, bits-24, budget⟩
  unless bits ≥ 24 && c.valid do
    throw (IO.userError "require SIZE > 0, power-of-two TILE dividing SIZE, and 24 ≤ BITS ≤ 40")
  return c

inductive Result where
  | sat (k : Nat) (xs : List Nat)
  | unsat
  | unknown (reason : String)

/-- Parse only the requested symbol names and nonnegative integer values.
    Solver text is never executed as Lean or passed to a shell. -/
def parseValues (names : List String) (output : String) : IO Result := do
  let fields := (output.splitToList (fun x => x.isWhitespace || x == '(' || x == ')')).filter (· != "")
  unless fields.length == 2 * names.length do
    throw (IO.userError "unexpected solver response length")
  let mut values := #[]
  for (name, i) in names.zipIdx do
    unless fields[2*i]? == some name do
      throw (IO.userError s!"expected solver assignment for {name}")
    values := values.push (← number fields[2*i+1]!)
  return .sat values[0]! (values.extract 1 values.size).toList

def solve (names : List String) (query : String) : IO Result := do
  let proc ← IO.Process.spawn {
    cmd := "z3", args := #["-smt2", "-in"], stdin := .piped, stdout := .piped }
  proc.stdin.putStr query
  proc.stdin.flush
  let status := (← proc.stdout.getLine).trimAscii.toString
  if status == "sat" then
    proc.stdin.putStrLn ("(get-value (" ++ String.intercalate " " names ++ "))")
  if status == "unknown" then proc.stdin.putStrLn "(get-info :reason-unknown)"
  proc.stdin.putStrLn "(exit)"
  proc.stdin.flush
  let text ← proc.stdout.readToEnd
  let rc ← proc.wait
  unless rc == 0 do throw (IO.userError s!"solver exit {rc}: {status} {text.take 180}")
  match status with
  | "unsat" => return .unsat
  | "unknown" => return .unknown text.trimAscii.toString
  | "sat" => parseValues names text
  | _ => throw (IO.userError s!"unexpected solver status: {status}")

def proofText (c : Domain) (xs : List Nat) (k out ref dist : Nat) (t : Trace) : String :=
  "import Check\nopen SamplingSearch\nset_option maxRecDepth 100000\n" ++
  "set_option maxHeartbeats 8000000\n\n" ++
  s!"def cfg : Domain := ⟨{c.size}, {c.tile}, {c.extra}, {c.budget}⟩\n" ++
  s!"def weights : List Nat := {xs}\n\n" ++
  s!"theorem checked : claim cfg weights {k} {out} {ref} {dist} = true := by\n" ++
  "  decide +kernel\n\n" ++
  s!"theorem counterexample : ∃ p u, legal cfg p u = true ∧ owns cfg p u {ref} = true ∧\n" ++
  s!"    (Model.trace (row cfg p) u).id = {out} ∧ ¬ owns cfg p u {out} = true ∧\n" ++
  s!"    gap cfg p u {out} = {dist} ∧ cfg.budget < {dist} := witness checked\n\n" ++
  s!"theorem path_checked : let t := Model.trace (row cfg weights) {k};\n" ++
  s!"    t.block = {t.block} ∧ t.lost = {t.lost} ∧ t.fallback = {t.fallback} ∧\n" ++
  s!"    (t.residual == 0) = {t.residual == 0} := by decide +kernel\n\n" ++
  "#print axioms counterexample\n#print axioms path_checked\n"

def certify (dir : System.FilePath) (source : String) : IO Unit := do
  let file := dir / "Witness.lean"
  IO.FS.writeFile file source
  let r ← IO.Process.output {cmd := "lake", args := #["env","lean",file.toString]}
  IO.FS.writeFile (dir / "proof.log") (r.stdout ++ r.stderr)
  unless r.exitCode == 0 do throw (IO.userError s!"proof failed, see {dir}/proof.log")

def runSearch (n : Nat) (dst query : String)
    (onCandidate : System.FilePath → Nat → List Nat → IO Unit) : IO UInt32 := do
  let dir := System.FilePath.mk dst
  if ← dir.pathExists then throw (IO.userError "choose a new output directory")
  IO.FS.createDirAll dir
  IO.FS.writeFile (dir / "query.smt2") query
  match ← solve (SMT.names n) query with
  | .sat k xs =>
    onCandidate dir k xs
    return 0
  | .unsat =>
    IO.FS.writeFile (dir / "result.json") "{\"status\":\"UNSAT\"}\n"
    IO.println "UNSAT (solver result, bounded domain only)"
    return 0
  | .unknown why =>
    IO.FS.writeFile (dir / "result.json") (Lean.Json.compress
      (Lean.Json.mkObj [("status", .str "UNKNOWN"), ("reason", .str why)]) ++ "\n")
    IO.println s!"UNKNOWN {why}"
    return 3

def sensitivity (p : Selection.Profile) (dst : String) : IO UInt32 := do
  unless p.valid do throw (IO.userError "invalid size, cutoff, ratio or floor")
  let (family,params) := match p with
    | .topK n k => ("topK",[n,k])
    | .topP n => ("topP",[n])
    | .minP n m => ("minP",[n,m])
    | .gumbel r d => ("gumbel",[r,d])
  runSearch p.nvars dst (Selection.Constraints.query p 20000 0) fun dir k xs => do
    unless Selection.differs p k xs do throw (IO.userError "unconfirmed sensitivity candidate")
    let (ref,alt) := Selection.masks p k xs
    let proof := "import Selection\nopen Selection\nset_option maxRecDepth 100000\n" ++
      "set_option maxHeartbeats 8000000\n\n" ++
      s!"def profile : Profile := .{family} " ++ String.intercalate " " (params.map toString) ++ "\n" ++
      s!"def values : List Nat := {xs}\n" ++
      s!"theorem sensitivity : differs profile {k} values = true ∧\n" ++
      s!"    masks profile {k} values = ({ref}, {alt}) := by decide +kernel\n" ++
      "#print axioms sensitivity\n"
    certify dir proof
    let json := Lean.Json.compress <| Lean.Json.mkObj [
      ("status", .str "CERTIFIED_SENSITIVITY"), ("family", .str family),
      ("params", Lean.toJson params), ("k", Lean.toJson k), ("values", Lean.toJson xs),
      ("reference", Lean.toJson ref), ("variant", Lean.toJson alt)]
    IO.FS.writeFile (dir / "result.json") (json ++ "\n")
    IO.println json

def saveInput (dir : System.FilePath) (c : Domain) (xs : List Nat) (k : Nat) : IO Unit := do
  let raw := String.intercalate "," (((scaled c xs).toList).map fun n => s!"1:{n}")
  IO.FS.writeFile (dir / "input.tsv") s!"smt\tprob\t{c.size}\t{raw}\t{k}\n"

def searchSupport (c : Domain) (dst : String) : IO UInt32 := do
  runSearch c.size dst (SMT.supportQuery c) fun dir k xs => do
    unless unsupported c xs k do throw (IO.userError "unconfirmed support violation")
    let some ref := (List.range c.size).find? (fun j => owns c xs k j)
      | throw (IO.userError "missing reference interval")
    let out := rowEndChoice c xs k
    let last := (trace (row c xs) k).id
    let proof := "import Check\nopen SamplingSearch\nset_option maxRecDepth 100000\n" ++
      "set_option maxHeartbeats 8000000\n\n" ++
      s!"def cfg : Domain := ⟨{c.size}, {c.tile}, {c.extra}, 0⟩\n" ++
      s!"def weights : List Nat := {xs}\n\n" ++
      s!"theorem violation : unsupported cfg weights {k} = true ∧\n" ++
      s!"    rowEndChoice cfg weights {k} = {out} ∧ owns cfg weights {k} {ref} = true ∧\n" ++
      s!"    (Model.trace (row cfg weights) {k}).fallback = true ∧\n" ++
      s!"    (Model.trace (row cfg weights) {k}).id = {last} ∧\n" ++
      s!"    0 < weights[{last}]?.getD 0 := by decide +kernel\n\n" ++
      s!"theorem excluded : ∀ u, owns cfg weights u {out} = false :=\n" ++
      "  empty_interval _ _ _ (by decide +kernel)\n#print axioms violation\n#print axioms excluded\n"
    certify dir proof
    saveInput dir c xs k
    let result := Lean.Json.compress <| Lean.Json.mkObj [
      ("status", .str "CERTIFIED_NO_SUPPORT"), ("size", Lean.toJson c.size),
      ("tile", Lean.toJson c.tile), ("bits", Lean.toJson (24+c.extra)),
      ("weights", Lean.toJson xs), ("k", Lean.toJson k), ("observed", Lean.toJson out),
      ("reference", Lean.toJson ref), ("last_positive", Lean.toJson last)]
    IO.FS.writeFile (dir / "result.json") (result ++ "\n")
    IO.println result

def inspectRow (c : Domain) (xs : List Nat) (k : Nat) (dst : Option System.FilePath) : IO Unit := do
  unless legal c xs k do throw (IO.userError "invalid coin, weights, geometry or FP32 total")
  let t := trace (row c xs) k
  let some ref := (List.range c.size).find? (fun j => owns c xs k j)
    | throw (IO.userError "missing reference interval")
  let d := gap c xs k t.id
  if let some dir := dst then
    unless claim c xs k t.id ref d do
      throw (IO.userError "solver candidate rejected by independent replay")
    certify dir (proofText c xs k t.id ref d t)
    saveInput dir c xs k
  let summary := Lean.Json.compress <| Lean.Json.mkObj [
    ("status", .str (if dst.isSome then "CERTIFIED" else "REPLAY")),
    ("size", Lean.toJson c.size), ("tile", Lean.toJson c.tile), ("bits", Lean.toJson (24+c.extra)),
    ("budget", Lean.toJson c.budget), ("weights", Lean.toJson xs), ("k", Lean.toJson k),
    ("observed", Lean.toJson t.id), ("reference", Lean.toJson ref), ("gap", Lean.toJson d),
    ("over", Lean.toJson (decide (d > c.budget))), ("block", Lean.toJson t.block),
    ("zero_residual", Lean.toJson (t.residual == 0)), ("fallback", Lean.toJson t.fallback),
    ("lost", Lean.toJson t.lost)]
  if let some dir := dst then IO.FS.writeFile (dir / "result.json") (summary ++ "\n")
  IO.println summary

def main (args : List String) : IO UInt32 := do
  match args with
  | ["--help"] => IO.println usage; return 0
  | ["topk", n, k, out] => sensitivity (.topK (← number n) (← number k)) out
  | ["topp", n, out] => sensitivity (.topP (← number n)) out
  | ["minp", n, m, out] => sensitivity (.minP (← number n) (← number m)) out
  | ["gumbel", ratio, floorDen, out] => sensitivity (.gumbel (← number ratio) (← number floorDen)) out
  | ["check", inputs, obs, budget] => Observation.check inputs obs (← number budget)
  | ["support", size, tile, bits, dst] =>
    searchSupport (← domain (← number size) (← number tile) (← number bits) 0) dst
  | "replay" :: tile :: bits :: e :: k :: ws =>
    let c ← domain ws.length (← number tile) (← number bits) (← number e)
    inspectRow c (← ws.mapM number) (← number k) none
    return 0
  | mode :: size :: tile :: bits :: e :: dst :: rest =>
    unless (mode == "solve" || mode == "control") && rest.length ≤ 2 do
      throw (IO.userError usage)
    let c ← domain (← number size) (← number tile) (← number bits) (← number e)
    let ms ← number (rest[0]?.getD "10000")
    let seed ← number (rest[1]?.getD "0")
    unless ms > 0 && ms ≤ 4294967295 && seed ≤ 4294967295 do
      throw (IO.userError "expected positive UInt32 timeout and UInt32 seed")
    runSearch c.size dst (SMT.query c (mode == "control") seed ms) fun dir k xs => do
      if mode == "control" then throw (IO.userError "negative control should never fail")
      inspectRow c xs k (some dir)
  | _ => throw (IO.userError usage)
