import Foundation
import GatewayBenchCore
import LLMGatewayKit

// Fault-injection benchmark. Replays a latency and error trace through five
// gateway setups in virtual time, and prints success rate, latency and cost.
//
//   swift run -c release LLMGatewayBench                       # the README numbers
//   swift run -c release LLMGatewayBench --trace my-trace.csv \
//       --primary anthropic:claude-haiku-5-5 --backup openai:gpt-5.4-mini
//   swift run -c release LLMGatewayBench --write-trace Benchmarks/traces/incident-30min.csv
//
// Record your own trace with RecordingProvider + TraceRecorder.csv().

var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let minutes = option("--minutes").flatMap(Double.init) ?? 30
let rate = option("--rps").flatMap(Double.init) ?? 1
let arrivalSeed = option("--arrival-seed").flatMap(UInt64.init) ?? 7
let jitterSeed = option("--jitter-seed").flatMap(UInt64.init) ?? 1
let primary = option("--primary") ?? IncidentScenario.primary
let backup = option("--backup") ?? IncidentScenario.backup

let trace: Trace
if let path = option("--trace") {
    do {
        trace = try Trace(csv: String(contentsOfFile: path, encoding: .utf8))
    } catch {
        FileHandle.standardError.write(Data("Could not read trace \(path): \(error)\n".utf8))
        exit(1)
    }
} else {
    // Two extra minutes so calls still in flight at the end have samples.
    trace = IncidentScenario.trace(minutes: minutes + 2, seed: option("--trace-seed").flatMap(UInt64.init) ?? 2026)
}

if let path = option("--write-trace") {
    try trace.csv.write(toFile: path, atomically: true, encoding: .utf8)
    print("Wrote \(trace.samples.values.map(\.count).reduce(0, +)) samples to \(path)")
    exit(0)
}

// --seeds N: repeat on N generated traces and arrival streams, and print the
// spread of the headline numbers. Shows how much the result depends on one draw.
if let n = option("--seeds").flatMap(Int.init), option("--trace") == nil {
    var single: [Double] = [], kit: [Double] = [], singleOK: [Double] = [], kitOK: [Double] = []
    let configs = StandardConfigs.all(primary: primary, backup: backup)
    var total = 0
    for s in 1...n {
        let t = IncidentScenario.trace(minutes: minutes + 2, seed: UInt64(1000 + s))
        let a = IncidentScenario.arrivals(minutes: minutes, perSecond: rate, seed: UInt64(2000 + s))
        total += a.count
        let first = BenchSummary(try Simulator(config: configs.first!, trace: t, seed: UInt64(s)).run(arrivals: a))
        let last = BenchSummary(try Simulator(config: configs.last!, trace: t, seed: UInt64(s)).run(arrivals: a))
        single.append(first.withinDeadline); kit.append(last.withinDeadline)
        singleOK.append(first.successRate); kitOK.append(last.successRate)
    }
    func spread(_ xs: [Double]) -> String {
        let s = xs.sorted()
        return "min \(BenchReport.pct(s.first!)), median \(BenchReport.pct(s[s.count / 2])), max \(BenchReport.pct(s.last!))"
    }
    print("\(n) seeds, \(total) requests in total")
    print("answered in <= 5 s, \(configs.first!.name): \(spread(single))")
    print("answered in <= 5 s, \(configs.last!.name): \(spread(kit))")
    print("answered, \(configs.first!.name): \(spread(singleOK))")
    print("answered, \(configs.last!.name): \(spread(kitOK))")
    exit(0)
}

let arrivals = IncidentScenario.arrivals(minutes: minutes, perSecond: rate, seed: arrivalSeed)
var rows: [BenchSummary] = []
for config in StandardConfigs.all(primary: primary, backup: backup) {
    let result = try Simulator(config: config, trace: trace, seed: jitterSeed).run(arrivals: arrivals)
    rows.append(BenchSummary(result))
}

if args.contains("--json") {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    print(String(decoding: try encoder.encode(rows), as: UTF8.self))
} else {
    print("Trace: \(option("--trace") ?? "built-in incident scenario"), \(Int(minutes)) min, n = \(arrivals.count) requests (Poisson, \(rate)/s, seed \(arrivalSeed))")
    print("Tokens per call: 600 in, 250 out. Prices: LLMPricing builtin table.\n")
    print(BenchReport.table(rows))
}
