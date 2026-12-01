//
//  MonteCarloTools.swift
//  BusinessMath MCP Server
//
//  Monte Carlo simulation tools for BusinessMath MCP Server
//

import Foundation
@preconcurrency import BusinessMath
import Numerics
import MCP
import SwiftMCPServer

// MARK: - Tool Registration

/// Returns all Monte Carlo simulation tools
public func getMonteCarloTools() -> [any MCPToolHandler] {
    return [
        CreateDistributionTool(),
        RunMonteCarloTool(),
        AnalyzeSimulationResultsTool(),
        CalculateValueAtRiskTool(),
        CalculateProbabilityTool(),
        SensitivityAnalysisTool(),
        TornadoAnalysisTool(),
        RunScenarioAnalysisTool()
    ]
}

// MARK: - Helper Functions

/// Validate distribution parameters before construction.
/// Catches invalid inputs that would cause crashes (precondition failures)
/// or nonsensical results (NaN, infinity) in the underlying library.
///
/// Called from CreateDistributionTool, RunMonteCarloTool, and AdvancedSimulationTools
/// to provide clear error messages instead of server crashes.
public func validateDistributionParameters(type: String, params: [String: Double]) throws {
    switch type {
    case "normal":
        if let stdDev = params["stdDev"], stdDev < 0 {
            throw ToolError.invalidArguments("Normal stdDev must be >= 0 (got \(stdDev))")
        }
    case "uniform":
        if let min = params["min"], let max = params["max"], min >= max {
            throw ToolError.invalidArguments("Uniform requires min < max (got min=\(min), max=\(max))")
        }
    case "triangular":
        if let min = params["min"], let max = params["max"] {
            if min >= max {
                throw ToolError.invalidArguments("Triangular requires min < max (got min=\(min), max=\(max))")
            }
            if let mode = params["mode"] {
                if mode < min || mode > max {
                    throw ToolError.invalidArguments("Triangular requires min <= mode <= max (got min=\(min), mode=\(mode), max=\(max))")
                }
            }
        }
    case "lognormal":
        if let mean = params["mean"], mean <= 0 {
            throw ToolError.invalidArguments("LogNormal mean must be > 0 (got \(mean))")
        }
        if let stdDev = params["stdDev"], stdDev < 0 {
            throw ToolError.invalidArguments("LogNormal stdDev must be >= 0 (got \(stdDev))")
        }
    case "exponential":
        if let rate = params["rate"], rate <= 0 {
            throw ToolError.invalidArguments("Exponential rate must be > 0 (got \(rate))")
        }
    case "beta":
        if let alpha = params["alpha"], alpha <= 0 {
            throw ToolError.invalidArguments("Beta alpha must be > 0 (got \(alpha))")
        }
        if let beta = params["beta"], beta <= 0 {
            throw ToolError.invalidArguments("Beta beta must be > 0 (got \(beta))")
        }
    case "gamma":
        if let shape = params["shape"], shape < 1 {
            throw ToolError.invalidArguments("Gamma shape must be >= 1 (got \(shape))")
        }
        if let scale = params["scale"], scale <= 0 {
            throw ToolError.invalidArguments("Gamma scale must be > 0 (got \(scale))")
        }
    case "weibull":
        if let shape = params["shape"], shape <= 0 {
            throw ToolError.invalidArguments("Weibull shape must be > 0 (got \(shape))")
        }
        if let scale = params["scale"], scale <= 0 {
            throw ToolError.invalidArguments("Weibull scale must be > 0 (got \(scale))")
        }
    case "chisquared":
        if let df = params["degreesOfFreedom"], df < 1 {
            throw ToolError.invalidArguments("Chi-Squared degreesOfFreedom must be >= 1 (got \(df))")
        }
    case "f":
        if let df1 = params["df1"], df1 < 1 {
            throw ToolError.invalidArguments("F distribution df1 must be >= 1 (got \(df1))")
        }
        if let df2 = params["df2"], df2 < 1 {
            throw ToolError.invalidArguments("F distribution df2 must be >= 1 (got \(df2))")
        }
    case "t":
        if let df = params["degreesOfFreedom"], df < 1 {
            throw ToolError.invalidArguments("T distribution degreesOfFreedom must be >= 1 (got \(df))")
        }
    case "pareto":
        if let scale = params["scale"], scale <= 0 {
            throw ToolError.invalidArguments("Pareto scale must be > 0 (got \(scale))")
        }
        if let shape = params["shape"], shape <= 0 {
            throw ToolError.invalidArguments("Pareto shape must be > 0 (got \(shape))")
        }
    case "logistic":
        if let stdDev = params["stdDev"], stdDev <= 0 {
            throw ToolError.invalidArguments("Logistic stdDev must be > 0 (got \(stdDev))")
        }
    case "geometric":
        if let p = params["p"] {
            if p <= 0 || p > 1 {
                throw ToolError.invalidArguments("Geometric p must be in (0, 1] (got \(p))")
            }
        }
    case "rayleigh":
        if let mean = params["mean"], mean <= 0 {
            throw ToolError.invalidArguments("Rayleigh mean must be > 0 (got \(mean))")
        }
    default:
        break // Unknown types handled elsewhere
    }
}

/// A distribution parameter that BusinessMath takes as a whole number: a gamma shape, or
/// degrees of freedom.
///
/// `validateDistributionParameters` refuses anything below 1 but lets a NaN through — every
/// comparison with one is false — and puts no ceiling on it, and `Int(_:)` stops the process
/// for both a NaN and a value past `Int.max`. The ceiling is also a bound on work: a gamma
/// variate is drawn by summing `shape` exponentials.
///
/// - Parameters:
///   - value: The caller's value.
///   - name: The parameter as the caller knows it, for the message.
/// - Returns: The value truncated to a whole number, as these parameters always were.
/// - Throws: `ToolError.invalidArguments` unless the value is a number from 1 to 1,000,000.
private func wholeDistributionParameter(_ value: Double, named name: String) throws -> Int {
    guard value.isFinite, value >= 1, value <= 1_000_000 else {
        throw ToolError.invalidArguments("\(name) must be a number from 1 to 1000000")
    }
    return Int(value)
}

/// Format a number with specified decimal places
private func formatNumber(_ value: Double, decimals: Int = 2) -> String {
    return value.formatDecimal(decimals: decimals)
}

/// Format a percentage (input is already in percentage form, e.g., 95.5 for 95.5%)

// MARK: - 1. Create Distribution

/// Create a probability distribution for Monte Carlo simulation.
///
/// Exposed to clients as the `create_distribution` tool.
public struct CreateDistributionTool: MCPToolHandler, Sendable {
    /// The `create_distribution` tool definition: name, description and input schema.
    public let tool = MCPTool(
        name: "create_distribution",
        description: """
        Create a probability distribution for Monte Carlo simulation.

        Supported distributions:
        • Normal (Gaussian): mean, stdDev - for continuous data with bell curve
        • Uniform: min, max - equal probability across range
        • Triangular: min, max, mode - for estimates with most likely value
        • Exponential: rate - for time between events
        • LogNormal: mean, stdDev - for multiplicative processes (e.g., stock prices)
        • Beta: alpha, beta - for probabilities/proportions (0-1)
        • Gamma: shape, scale - for waiting times
        • Weibull: shape, scale - for reliability/failure analysis
        • ChiSquared: degreesOfFreedom - for goodness-of-fit tests, variance estimation
        • F: df1, df2 - for ANOVA, comparing variances
        • T: degreesOfFreedom - for small-sample inference, confidence intervals
        • Pareto: scale, shape - for wealth distribution, 80/20 rule modeling
        • Logistic: mean, stdDev - for growth models, S-curves
        • Geometric: p - for discrete "time until first success" models
        • Rayleigh: mean - for magnitude modeling (wind speed, wave height)

        Returns distribution parameters and sample values for verification.

        Example: Create normal distribution for revenue uncertainty
        """,
        inputSchema: MCPToolInputSchema(
            properties: [
                "type": MCPSchemaProperty(
                    type: "string",
                    description: "Distribution type",
                    enum: ["normal", "uniform", "triangular", "exponential", "lognormal", "beta", "gamma", "weibull", "chisquared", "f", "t", "pareto", "logistic", "geometric", "rayleigh"]
                ),
                "parameters": MCPSchemaProperty(
                    type: "object",
                    description: """
                    Distribution parameters (varies by type):
                    • normal: {mean, stdDev}
                    • uniform: {min, max}
                    • triangular: {min, max, mode}
                    • exponential: {rate}
                    • lognormal: {mean, stdDev}
                    • beta: {alpha, beta}
                    • gamma: {shape, scale}
                    • weibull: {shape, scale}
                    • chisquared: {degreesOfFreedom}
                    • f: {df1, df2}
                    • t: {degreesOfFreedom}
                    • pareto: {scale, shape}
                    • logistic: {mean, stdDev}
                    • geometric: {p}
                    • rayleigh: {mean}
                    """
                ),
                "sampleSize": MCPSchemaProperty(
                    type: "number",
                    description: "Number of sample values to generate for verification (default: 10)"
                )
            ],
            required: ["type", "parameters"]
        )
    )

    /// Creates the `create_distribution` handler.
    public init() {}

    /// Runs `create_distribution` against the caller's arguments.
    /// - Parameter arguments: Values keyed by the input schema's property names.
    /// - Returns: The tool's formatted result.
    /// - Throws: If a required argument is missing or the computation fails.
    public func execute(arguments: [String: AnyCodable]?) async throws -> MCPToolCallResult {
        guard let args = arguments else {
            throw ToolError.invalidArguments("Missing arguments")
        }

        let type = try args.getString("type")
        let sampleSize = args.getIntOptional("sampleSize") ?? 10

        guard let parametersDict = args["parameters"]?.value as? [String: AnyCodable] else {
            throw ToolError.invalidArguments("Missing or invalid parameters")
        }

        // Helper to extract Double from AnyCodable (handles both Double and Int)
        func getParam(_ key: String) -> Double? {
            if let d = parametersDict[key]?.value as? Double { return d }
            if let i = parametersDict[key]?.value as? Int { return Double(i) }
            return nil
        }

        var samples: [Double] = []
        var distInfo: String = ""

        // Build params dict and validate before constructing any distribution
        var validationParams: [String: Double] = [:]
        for (key, value) in parametersDict {
            if let d = value.value as? Double { validationParams[key] = d }
            else if let i = value.value as? Int { validationParams[key] = Double(i) }
        }
        try validateDistributionParameters(type: type, params: validationParams)

        switch type {
        case "normal":
            guard let mean = getParam("mean"),
                  let stdDev = getParam("stdDev") else {
                throw ToolError.invalidArguments("Normal distribution requires 'mean' and 'stdDev'")
            }
            distInfo = "Normal(μ=\(formatNumber(mean, decimals: 2)), σ=\(formatNumber(stdDev, decimals: 2)))"
            let dist = DistributionNormal(mean, stdDev)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "uniform":
            guard let min = getParam("min"),
                  let max = getParam("max") else {
                throw ToolError.invalidArguments("Uniform distribution requires 'min' and 'max'")
            }
            distInfo = "Uniform(min=\(formatNumber(min, decimals: 2)), max=\(formatNumber(max, decimals: 2)))"
            let dist = DistributionUniform(min, max)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "triangular":
            guard let min = getParam("min"),
                  let max = getParam("max"),
                  let mode = getParam("mode") else {
                throw ToolError.invalidArguments("Triangular distribution requires 'min', 'max', and 'mode'")
            }
            distInfo = "Triangular(min=\(formatNumber(min, decimals: 2)), mode=\(formatNumber(mode, decimals: 2)), max=\(formatNumber(max, decimals: 2)))"
            let dist = DistributionTriangular(low: min, high: max, base: mode)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "exponential":
            guard let rate = getParam("rate") else {
                throw ToolError.invalidArguments("Exponential distribution requires 'rate'")
            }
            distInfo = "Exponential(λ=\(formatNumber(rate, decimals: 4)))"
            let dist = DistributionExponential(rate)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "lognormal":
            guard let mean = getParam("mean"),
                  let stdDev = getParam("stdDev") else {
                throw ToolError.invalidArguments("LogNormal distribution requires 'mean' and 'stdDev'")
            }
            guard mean > 0 else {
                throw ToolError.invalidArguments("LogNormal mean must be positive")
            }
            // Convert desired lognormal mean/stdDev to underlying normal μ/σ
            let varianceRatio = (stdDev / mean) * (stdDev / mean)
            let sigma2 = Foundation.log(1.0 + varianceRatio)
            let mu = Foundation.log(mean) - sigma2 / 2.0
            let sigma = Foundation.sqrt(sigma2)
            distInfo = "LogNormal(μ=\(formatNumber(mean, decimals: 2)), σ=\(formatNumber(stdDev, decimals: 2)))"
            let dist = DistributionLogNormal(mu, sigma)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "beta":
            guard let alpha = getParam("alpha"),
                  let beta = getParam("beta") else {
                throw ToolError.invalidArguments("Beta distribution requires 'alpha' and 'beta'")
            }
            distInfo = "Beta(α=\(formatNumber(alpha, decimals: 2)), β=\(formatNumber(beta, decimals: 2)))"
            let dist = DistributionBeta(alpha: alpha, beta: beta)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "gamma":
            guard let shape = getParam("shape"),
                  let scale = getParam("scale") else {
                throw ToolError.invalidArguments("Gamma distribution requires 'shape' and 'scale'")
            }
            distInfo = "Gamma(k=\(formatNumber(shape, decimals: 2)), θ=\(formatNumber(scale, decimals: 2)))"
            guard scale > 0 else {
                throw ToolError.invalidArguments("Gamma scale must be greater than zero")
            }
            let wholeShape = try wholeDistributionParameter(shape, named: "Gamma shape")
            let dist = DistributionGamma(r: wholeShape, λ: 1.0 / scale)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "weibull":
            guard let shape = getParam("shape"),
                  let scale = getParam("scale") else {
                throw ToolError.invalidArguments("Weibull distribution requires 'shape' and 'scale'")
            }
            distInfo = "Weibull(k=\(formatNumber(shape, decimals: 2)), λ=\(formatNumber(scale, decimals: 2)))"
            let dist = DistributionWeibull(shape: shape, scale: scale)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "chisquared":
            guard let df = getParam("degreesOfFreedom") else {
                throw ToolError.invalidArguments("Chi-Squared distribution requires 'degreesOfFreedom'")
            }
            distInfo = "Chi-Squared(df=\(formatNumber(df, decimals: 0)))"
            let wholeDf = try wholeDistributionParameter(df, named: "Chi-Squared degreesOfFreedom")
            let dist = DistributionChiSquared(degreesOfFreedom: wholeDf)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "f":
            guard let df1 = getParam("df1"),
                  let df2 = getParam("df2") else {
                throw ToolError.invalidArguments("F distribution requires 'df1' and 'df2'")
            }
            distInfo = "F(df1=\(formatNumber(df1, decimals: 0)), df2=\(formatNumber(df2, decimals: 0)))"
            let wholeDf1 = try wholeDistributionParameter(df1, named: "F distribution df1")
            let wholeDf2 = try wholeDistributionParameter(df2, named: "F distribution df2")
            let dist = DistributionF(df1: wholeDf1, df2: wholeDf2)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "t":
            guard let df = getParam("degreesOfFreedom") else {
                throw ToolError.invalidArguments("T distribution requires 'degreesOfFreedom'")
            }
            distInfo = "T(df=\(formatNumber(df, decimals: 0)))"
            let wholeDf = try wholeDistributionParameter(df, named: "T distribution degreesOfFreedom")
            let dist = DistributionT(degreesOfFreedom: wholeDf)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "pareto":
            guard let scale = getParam("scale"),
                  let shape = getParam("shape") else {
                throw ToolError.invalidArguments("Pareto distribution requires 'scale' and 'shape'")
            }
            distInfo = "Pareto(xₘ=\(formatNumber(scale, decimals: 2)), α=\(formatNumber(shape, decimals: 2)))"
            let dist = DistributionPareto(scale: scale, shape: shape)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "logistic":
            guard let mean = getParam("mean"),
                  let stdDev = getParam("stdDev") else {
                throw ToolError.invalidArguments("Logistic distribution requires 'mean' and 'stdDev'")
            }
            distInfo = "Logistic(μ=\(formatNumber(mean, decimals: 2)), σ=\(formatNumber(stdDev, decimals: 2)))"
            let dist = DistributionLogistic(mean, stdDev)
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        case "geometric":
            guard let p = getParam("p") else {
                throw ToolError.invalidArguments("Geometric distribution requires 'p' (probability)")
            }
            guard let dist = DistributionGeometric(p) else {
                throw ToolError.invalidArguments("Geometric p must be in (0, 1] (got \(p))")
            }
            distInfo = "Geometric(p=\(formatNumber(p, decimals: 4)))"
            for _ in 0..<sampleSize {
                samples.append(Double(dist.next()))
            }

        case "rayleigh":
            guard let mean = getParam("mean") else {
                throw ToolError.invalidArguments("Rayleigh distribution requires 'mean'")
            }
            distInfo = "Rayleigh(μ=\(formatNumber(mean, decimals: 2)))"
            // The library takes the scale parameter σ; this tool's published schema takes
            // the mean, and a Rayleigh's mean is σ√(π/2). Converting here keeps the
            // server's contract stable across the library's rename.
            let dist = DistributionRayleigh(scale: mean / (Double.pi / 2).squareRoot())
            for _ in 0..<sampleSize {
                samples.append(dist.next())
            }

        default:
            throw ToolError.invalidArguments("Unknown distribution type: \(type)")
        }

        let sampleMean = mean(samples)
        let sampleStdDev = stdDev(samples, .sample)

        var output = """
        Distribution Created: \(distInfo)

        Sample Statistics (\(sampleSize) samples):
        • Mean: \(formatNumber(sampleMean, decimals: 4))
        • Std Dev: \(formatNumber(sampleStdDev, decimals: 4))
        • Min: \(formatNumber(samples.min() ?? 0, decimals: 4))
        • Max: \(formatNumber(samples.max() ?? 0, decimals: 4))

        Sample Values:
        """

        for (i, sample) in samples.prefix(10).enumerated() {
            output += "\n  \(i + 1). \(formatNumber(sample, decimals: 4))"
        }

        output += """


        Use this distribution in Monte Carlo simulations with run_monte_carlo.
        """

        return .success(text: output)
    }
}

// MARK: - 2. Run Monte Carlo Simulation

/// Run a Monte Carlo simulation to model uncertainty and risk.
///
/// Exposed to clients as the `run_monte_carlo` tool.
public struct RunMonteCarloTool: MCPToolHandler, Sendable {
    /// The `run_monte_carlo` tool definition: name, description and input schema.
    public let tool = MCPTool(
        name: "run_monte_carlo",
        description: """
        Run a Monte Carlo simulation to model uncertainty and risk.

        This tool simulates thousands of scenarios by randomly sampling from
        probability distributions you define for uncertain inputs, then
        calculates an outcome for each scenario.

        REQUIRED STRUCTURE:
        {
          "inputs": [
            {
              "name": "Revenue",
              "distribution": "normal",
              "parameters": {"mean": 1000000, "stdDev": 200000}
            }
          ],
          "calculation": "{0}",
          "iterations": 10000
        }

        COMPLETE EXAMPLES:

        1. Simple Revenue Model:
        {
          "inputs": [{
            "name": "Revenue",
            "distribution": "normal",
            "parameters": {"mean": 1000000, "stdDev": 200000}
          }],
          "calculation": "{0}",
          "iterations": 10000
        }

        2. Profit Model (Revenue - Costs):
        {
          "inputs": [
            {
              "name": "Revenue",
              "distribution": "normal",
              "parameters": {"mean": 1000000, "stdDev": 200000}
            },
            {
              "name": "Costs",
              "distribution": "normal",
              "parameters": {"mean": 600000, "stdDev": 100000}
            }
          ],
          "calculation": "{0} - {1}",
          "iterations": 10000
        }

        Returns comprehensive statistics, percentiles, and risk metrics.
        """,
        inputSchema: MCPToolInputSchema(
            properties: [
                "inputs": MCPSchemaProperty(
                    type: "array",
                    description: """
                    Array of uncertain input variables. Each object must have:
                    • name (string): Variable name (e.g., "Revenue", "Costs")
                    • distribution (string): Distribution type (see full list below)
                    • parameters (object): Distribution-specific parameters

                    Supported distributions (15 total):
                    • normal: {mean, stdDev} - Bell curve, continuous symmetric
                    • uniform: {min, max} - Equal probability across range
                    • triangular: {min, max, mode} - Three-point estimate
                    • lognormal: {mean, stdDev} - For multiplicative processes (stock prices)
                    • exponential: {rate} - Time between events
                    • beta: {alpha, beta} - Bounded (0-1), flexible shape
                    • gamma: {shape, scale} - Waiting times, durations
                    • weibull: {shape, scale} - Reliability, failure analysis
                    • chisquared: {degreesOfFreedom} - Goodness-of-fit tests
                    • f: {df1, df2} - ANOVA, variance comparison
                    • t: {degreesOfFreedom} - Small sample inference
                    • pareto: {scale, shape} - 80/20 rule, wealth distribution
                    • logistic: {mean, stdDev} - Growth models, S-curves
                    • geometric: {p} - Trials until first success
                    • rayleigh: {mean} - Magnitude modeling (wind, waves)

                    Example:
                    [
                      {
                        "name": "Stock Price",
                        "distribution": "lognormal",
                        "parameters": {"mean": 100, "stdDev": 20}
                      },
                      {
                        "name": "Success Probability",
                        "distribution": "beta",
                        "parameters": {"alpha": 5, "beta": 2}
                      }
                    ]
                    """,
                    items: MCPSchemaItems(type: "object")
                ),
                "calculation": MCPSchemaProperty(
                    type: "string",
                    description: """
                    Formula combining inputs using {0}, {1}, {2}, etc.
                    Examples:
                    • Profit: "{0} - {1}" (Revenue - Costs)
                    • Margin: "({0} - {1}) / {0}" ((Revenue - Costs) / Revenue)
                    • Growth: "{0} * (1 + {1})" (Base * (1 + Rate))
                    An input whose name is an identifier (letters, digits and underscores, not
                    starting with a digit) can also be written by name: "revenue - costs".

                    \(CallerFormula.syntaxSummary)
                    """
                ),
                "iterations": MCPSchemaProperty(
                    type: "number",
                    description: "Number of simulation iterations (default: 10000, recommended: 1000-100000)"
                )
            ],
            required: ["inputs", "calculation"]
        )
    )

    /// Creates the `run_monte_carlo` handler.
    public init() {}

    /// Runs `run_monte_carlo` against the caller's arguments.
    /// - Parameter arguments: Values keyed by the input schema's property names.
    /// - Returns: The tool's formatted result.
    /// - Throws: If a required argument is missing or the computation fails.
    public func execute(arguments: [String: AnyCodable]?) async throws -> MCPToolCallResult {
        guard let args = arguments else {
            throw ToolError.invalidArguments("Missing arguments")
        }

        // Extract array of AnyCodable objects
        guard let inputsAnyCodable = args["inputs"]?.value as? [AnyCodable] else {
            throw ToolError.invalidArguments("Missing or invalid 'inputs' array")
        }

        let calculation = try args.getString("calculation")
        let iterations = args.getIntOptional("iterations") ?? 10000

        guard iterations > 0 && iterations <= 1_000_000 else {
            throw ToolError.invalidArguments("Iterations must be between 1 and 1,000,000")
        }

        // Parse inputs and create distributions
        var simulationInputs: [SimulationInput] = []

        for (index, inputAnyCodable) in inputsAnyCodable.enumerated() {
            guard let inputDict = inputAnyCodable.value as? [String: AnyCodable] else {
                throw ToolError.invalidArguments("inputs[\(index)] must be an object")
            }

            guard let name = inputDict["name"]?.value as? String,
                  let distType = inputDict["distribution"]?.value as? String,
                  let paramsAnyCodable = inputDict["parameters"]?.value as? [String: AnyCodable] else {
                throw ToolError.invalidArguments("Each input must have 'name', 'distribution', and 'parameters'")
            }

            // Extract parameters as doubles
            var params: [String: Double] = [:]
            for (key, value) in paramsAnyCodable {
                if let doubleVal = value.value as? Double {
                    params[key] = doubleVal
                } else if let intVal = value.value as? Int {
                    params[key] = Double(intVal)
                } else {
                    throw ToolError.invalidArguments("Parameter '\(key)' must be a number")
                }
            }

            // Validate parameters before constructing any distribution
            try validateDistributionParameters(type: distType, params: params)

            // Create SimulationInput directly based on distribution type
            let simInput: SimulationInput
            switch distType {
            case "normal":
                guard let mean = params["mean"], let stdDev = params["stdDev"] else {
                    throw ToolError.invalidArguments("Normal distribution requires 'mean' and 'stdDev'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionNormal(mean, stdDev))

            case "uniform":
                guard let min = params["min"], let max = params["max"] else {
                    throw ToolError.invalidArguments("Uniform distribution requires 'min' and 'max'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionUniform(min, max))

            case "triangular":
                guard let min = params["min"], let max = params["max"], let mode = params["mode"] else {
                    throw ToolError.invalidArguments("Triangular distribution requires 'min', 'max', and 'mode'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionTriangular(low: min, high: max, base: mode))

            case "lognormal":
                guard let mean = params["mean"], let stdDev = params["stdDev"] else {
                    throw ToolError.invalidArguments("LogNormal distribution requires 'mean' and 'stdDev'")
                }
                guard mean > 0 else {
                    throw ToolError.invalidArguments("LogNormal mean must be positive")
                }
                // Convert desired lognormal mean/stdDev to underlying normal μ/σ
                let varianceRatio = (stdDev / mean) * (stdDev / mean)
                let sigma2 = Foundation.log(1.0 + varianceRatio)
                let mu = Foundation.log(mean) - sigma2 / 2.0
                let sigma = Foundation.sqrt(sigma2)
                simInput = SimulationInput(name: name, distribution: DistributionLogNormal(mu, sigma))

            case "exponential":
                guard let rate = params["rate"] else {
                    throw ToolError.invalidArguments("Exponential distribution requires 'rate'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionExponential(rate))

            case "beta":
                guard let alpha = params["alpha"], let beta = params["beta"] else {
                    throw ToolError.invalidArguments("Beta distribution requires 'alpha' and 'beta'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionBeta(alpha: alpha, beta: beta))

            case "gamma":
                guard let shape = params["shape"], let scale = params["scale"] else {
                    throw ToolError.invalidArguments("Gamma distribution requires 'shape' and 'scale'")
                }
                guard scale > 0 else {
                    throw ToolError.invalidArguments("Gamma scale must be greater than zero")
                }
                simInput = SimulationInput(name: name, distribution: DistributionGamma(
                    r: try wholeDistributionParameter(shape, named: "Gamma shape"), λ: 1.0 / scale))

            case "weibull":
                guard let shape = params["shape"], let scale = params["scale"] else {
                    throw ToolError.invalidArguments("Weibull distribution requires 'shape' and 'scale'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionWeibull(shape: shape, scale: scale))

            case "chisquared":
                guard let df = params["degreesOfFreedom"] else {
                    throw ToolError.invalidArguments("Chi-Squared distribution requires 'degreesOfFreedom'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionChiSquared(
                    degreesOfFreedom: try wholeDistributionParameter(df, named: "Chi-Squared degreesOfFreedom")))

            case "f":
                guard let df1 = params["df1"], let df2 = params["df2"] else {
                    throw ToolError.invalidArguments("F distribution requires 'df1' and 'df2'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionF(
                    df1: try wholeDistributionParameter(df1, named: "F distribution df1"),
                    df2: try wholeDistributionParameter(df2, named: "F distribution df2")))

            case "t":
                guard let df = params["degreesOfFreedom"] else {
                    throw ToolError.invalidArguments("T distribution requires 'degreesOfFreedom'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionT(
                    degreesOfFreedom: try wholeDistributionParameter(df, named: "T distribution degreesOfFreedom")))

            case "pareto":
                guard let scale = params["scale"], let shape = params["shape"] else {
                    throw ToolError.invalidArguments("Pareto distribution requires 'scale' and 'shape'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionPareto(scale: scale, shape: shape))

            case "logistic":
                guard let mean = params["mean"], let stdDev = params["stdDev"] else {
                    throw ToolError.invalidArguments("Logistic distribution requires 'mean' and 'stdDev'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionLogistic(mean, stdDev))

            case "geometric":
                guard let p = params["p"] else {
                    throw ToolError.invalidArguments("Geometric distribution requires 'p' (probability)")
                }
                guard let geometricDist = DistributionGeometric(p) else {
                    throw ToolError.invalidArguments("Geometric p must be in (0, 1] (got \(p))")
                }
                simInput = SimulationInput(name: name, distribution: geometricDist)

            case "rayleigh":
                guard let mean = params["mean"] else {
                    throw ToolError.invalidArguments("Rayleigh distribution requires 'mean'")
                }
                simInput = SimulationInput(name: name, distribution: DistributionRayleigh(scale: mean / (Double.pi / 2).squareRoot()))

            default:
                throw ToolError.invalidArguments("Unsupported distribution type for simulation: \(distType). Supported: normal, uniform, triangular, lognormal, exponential, beta, gamma, weibull, chisquared, f, t, pareto, logistic, geometric, rayleigh")
            }
            simulationInputs.append(simInput)
        }

        // Check the formula before any iteration runs.
        let formula = try CallerFormula(
            calculation, argument: "calculation", names: simulationInputs.map(\.name))

        // Create and run simulation. The model callback cannot throw, so a failure is recorded
        // and the run fails with it: one iteration without a value is not a zero.
        var simulation = MonteCarloSimulation(iterations: iterations) { inputs in
            formula.recordedValue(at: inputs)
        }

        for input in simulationInputs {
            simulation.addInput(input)
        }

        let results: SimulationResults
        do {
            results = try await simulation.run()
        } catch {
            try formula.throwIfFailed()
            throw error
        }
        try formula.throwIfFailed()

        // Format output
        let inputNames = simulationInputs.map { $0.name }.joined(separator: ", ")

        let output = """
        Monte Carlo Simulation Results:

        Model:
        • Calculation: \(calculation)
        • Input Variables: \(inputNames)
        • Iterations: \(formatNumber(Double(iterations), decimals: 0))

        Outcome Statistics:
        • Mean: \(formatNumber(results.statistics.mean, decimals: 2))
        • Median: \(formatNumber(results.statistics.median, decimals: 2))
        • Std Dev: \(formatNumber(results.statistics.stdDev, decimals: 2))
        • Min: \(formatNumber(results.statistics.min, decimals: 2))
        • Max: \(formatNumber(results.statistics.max, decimals: 2))
        • Skewness: \(formatNumber(results.statistics.skewness, decimals: 3))

        Confidence Intervals:
        • 90% CI: [\(formatNumber(results.statistics.ci90.low, decimals: 2)), \(formatNumber(results.statistics.ci90.high, decimals: 2))]
        • 95% CI: [\(formatNumber(results.statistics.ci95.low, decimals: 2)), \(formatNumber(results.statistics.ci95.high, decimals: 2))]
        • 99% CI: [\(formatNumber(results.statistics.ci99.low, decimals: 2)), \(formatNumber(results.statistics.ci99.high, decimals: 2))]

        Percentiles:
        • 5th: \(formatNumber(results.percentiles.p5, decimals: 2))
        • 25th (Q1): \(formatNumber(results.percentiles.p25, decimals: 2))
        • 50th (Median): \(formatNumber(results.percentiles.p50, decimals: 2))
        • 75th (Q3): \(formatNumber(results.percentiles.p75, decimals: 2))
        • 95th: \(formatNumber(results.percentiles.p95, decimals: 2))

        Use analyze_simulation_results for additional analysis (probabilities, VaR, etc.)
        """

        return .success(text: output)
    }
}

// MARK: - 3. Analyze Simulation Results

/// Perform detailed analysis on simulation outcome values.
///
/// Exposed to clients as the `analyze_simulation_results` tool.
public struct AnalyzeSimulationResultsTool: MCPToolHandler, Sendable {
    /// The `analyze_simulation_results` tool definition: name, description and input schema.
    public let tool = MCPTool(
        name: "analyze_simulation_results",
        description: """
        Perform detailed analysis on simulation outcome values.

        Provides comprehensive statistical analysis including:
        • Descriptive statistics
        • Percentile analysis
        • Probability calculations
        • Risk metrics
        • Distribution visualization (histogram data)

        Input the raw simulation outcome values from a Monte Carlo simulation.

        Example: Analyze profit/loss distribution from previous simulation
        """,
        inputSchema: MCPToolInputSchema(
            properties: [
                "values": MCPSchemaProperty(
                    type: "array",
                    description: "Simulation outcome values to analyze",
                    items: MCPSchemaItems(type: "number")
                ),
                "label": MCPSchemaProperty(
                    type: "string",
                    description: "Optional label for the metric (e.g., 'Profit', 'NPV', 'Revenue')"
                )
            ],
            required: ["values"]
        )
    )

    private static let valuesSpreadMessage =
        "values must be finite numbers whose spread (max - min) is also a finite number"

    /// Creates the `analyze_simulation_results` handler.
    public init() {}

    /// Runs `analyze_simulation_results` against the caller's arguments.
    /// - Parameter arguments: Values keyed by the input schema's property names.
    /// - Returns: The tool's formatted result.
    /// - Throws: If a required argument is missing or the computation fails.
    public func execute(arguments: [String: AnyCodable]?) async throws -> MCPToolCallResult {
        guard let args = arguments else {
            throw ToolError.invalidArguments("Missing arguments")
        }

        let values = try args.getDoubleArray("values")
        let label = args.getStringOptional("label") ?? "Outcome"

        guard !values.isEmpty else {
            throw ToolError.invalidArguments("Values array cannot be empty")
        }

        // The histogram's bins are (max − min) / 20 wide. Values that are each finite can
        // still lie further apart than a Double can express, and then the width is infinite,
        // the first bin's lower bound is NaN, and building that range stops the process.
        guard let lowestValue = values.min(), let highestValue = values.max(),
              (highestValue - lowestValue).isFinite else {
            throw ToolError.invalidArguments(Self.valuesSpreadMessage)
        }

        let results = SimulationResults(values: values)

        // Generate histogram
        let histogram = results.histogram(bins: 20)
        let maxCount = histogram.map { $0.count }.max() ?? 1
		
		// Determine decimal places based on value magnitude
		let maxValue = histogram.map { $0.range.upperBound }.max() ?? 1.0
		// A NaN is neither above 1000 nor above 10, so it would be given two decimal places
		// as though it were a small number.
		guard maxValue.isFinite else {
			throw ToolError.invalidArguments(Self.valuesSpreadMessage)
		}
		let decimalPlaces: Int
		if maxValue > 1000 {
			decimalPlaces = 0
		} else if maxValue > 10 {
			decimalPlaces = 1
		} else {
			decimalPlaces = 2
		}

        var histogramText = "\n\nDistribution Histogram (20 bins):\n"
        for bin in histogram {
            // An empty histogram has no tallest bar to scale against.
            let tallestBin = Double(maxCount)
            let barLength = tallestBin > 0 ? Int(Double(bin.count) / tallestBin * 40) : 0
            let bar = String(repeating: "█", count: barLength)
			let percentage = Double(bin.count) / Double(values.count)
			
			histogramText += "[\(bin.range.lowerBound.number(decimalPlaces).paddingLeft(toLength: 8)) - \(bin.range.upperBound.number(decimalPlaces).paddingLeft(toLength: 8))):  \(bar) \("\(bin.count)".paddingLeft(toLength: 4)) (\(percentage.percent(1)))\n"
        }

        let output = """
        Simulation Analysis: \(label)

        Sample Size: \(formatNumber(Double(values.count), decimals: 0)) iterations

        Central Tendency:
        • Mean: \(formatNumber(results.statistics.mean, decimals: 2))
        • Median: \(formatNumber(results.statistics.median, decimals: 2))

        Dispersion:
        • Std Dev: \(formatNumber(results.statistics.stdDev, decimals: 2))
        • Variance: \(formatNumber(results.statistics.variance, decimals: 2))
        • Range: \(formatNumber(results.statistics.max - results.statistics.min, decimals: 2))
        • Min: \(formatNumber(results.statistics.min, decimals: 2))
        • Max: \(formatNumber(results.statistics.max, decimals: 2))

        Distribution Shape:
        • Skewness: \(formatNumber(results.statistics.skewness, decimals: 3))
          \(abs(results.statistics.skewness) < 0.5 ? "(Approximately symmetric)" :
            results.statistics.skewness > 0 ? "(Right-skewed)" : "(Left-skewed)")

        Percentiles:
        • P5: \(formatNumber(results.percentiles.p5, decimals: 2))
        • P10: \(formatNumber(results.percentiles.p10, decimals: 2))
        • P25 (Q1): \(formatNumber(results.percentiles.p25, decimals: 2))
        • P50 (Median): \(formatNumber(results.percentiles.p50, decimals: 2))
        • P75 (Q3): \(formatNumber(results.percentiles.p75, decimals: 2))
        • P90: \(formatNumber(results.percentiles.p90, decimals: 2))
        • P95: \(formatNumber(results.percentiles.p95, decimals: 2))
        • P99: \(formatNumber(results.percentiles.p99, decimals: 2))

        Confidence Intervals:
        • 90%: [\(formatNumber(results.statistics.ci90.low, decimals: 2)), \(formatNumber(results.statistics.ci90.high, decimals: 2))]
        • 95%: [\(formatNumber(results.statistics.ci95.low, decimals: 2)), \(formatNumber(results.statistics.ci95.high, decimals: 2))]
        • 99%: [\(formatNumber(results.statistics.ci99.low, decimals: 2)), \(formatNumber(results.statistics.ci99.high, decimals: 2))]
        \(histogramText)
        """

        return .success(text: output)
    }
}

// MARK: - 4. Calculate Value at Risk (VaR)

/// Calculate Value at Risk (VaR) from simulation results.
///
/// Exposed to clients as the `calculate_simulation_var` tool.
public struct CalculateValueAtRiskTool: MCPToolHandler, Sendable {
    /// The `calculate_simulation_var` tool definition: name, description and input schema.
    public let tool = MCPTool(
        name: "calculate_simulation_var",
        description: """
        Calculate Value at Risk (VaR) from simulation results.

        VaR answers: "What is the maximum loss we expect with X% confidence?"

        For example, 95% VaR = -$100,000 means:
        "We are 95% confident that losses will not exceed $100,000"
        or equivalently:
        "There is a 5% chance of losing more than $100,000"

        Commonly used confidence levels:
        • 90% VaR (10th percentile for losses)
        • 95% VaR (5th percentile for losses)
        • 99% VaR (1st percentile for losses)

        Example: Determine worst-case portfolio loss with 95% confidence
        """,
        inputSchema: MCPToolInputSchema(
            properties: [
                "values": MCPSchemaProperty(
                    type: "array",
                    description: "Simulation outcome values (e.g., profit/loss, returns)",
                    items: MCPSchemaItems(type: "number")
                ),
                "confidenceLevel": MCPSchemaProperty(
                    type: "number",
                    description: "Confidence level (e.g., 0.95 for 95% VaR, 0.99 for 99% VaR). Default: 0.95"
                )
            ],
            required: ["values"]
        )
    )

    /// Creates the `calculate_simulation_var` handler.
    public init() {}

    /// Runs `calculate_simulation_var` against the caller's arguments.
    /// - Parameter arguments: Values keyed by the input schema's property names.
    /// - Returns: The tool's formatted result.
    /// - Throws: If a required argument is missing or the computation fails.
    public func execute(arguments: [String: AnyCodable]?) async throws -> MCPToolCallResult {
        guard let args = arguments else {
            throw ToolError.invalidArguments("Missing arguments")
        }

        let values = try args.getDoubleArray("values")
        let confidenceLevel = args.getDoubleOptional("confidenceLevel") ?? 0.95

        guard !values.isEmpty else {
            throw ToolError.invalidArguments("Values array cannot be empty")
        }

        guard confidenceLevel > 0 && confidenceLevel < 1 else {
            throw ToolError.invalidArguments("Confidence level must be between 0 and 1")
        }

        let results = SimulationResults(values: values)

        // VaR is the percentile at (1 - confidence level)
        // For 95% confidence, we look at the 5th percentile
        let percentileLevel = 1.0 - confidenceLevel
        let sortedValues = values.sorted()
        // The position is clamped to the last element while it is still a Double; the
        // confidence guard above keeps it at or above zero.
        let lastPosition = Double(sortedValues.count - 1)
        let position = min((percentileLevel * Double(values.count)).rounded(.down), lastPosition)
        guard position.isFinite, position >= 0, position <= lastPosition else {
            throw ToolError.invalidArguments("Confidence level must be between 0 and 1")
        }
        let index = Int(position)
        let varValue = sortedValues[index]

        // Calculate conditional VaR (CVaR / Expected Shortfall)
        let worseValues = sortedValues.prefix(index + 1)
        let cvar = worseValues.isEmpty ? varValue : mean(Array(worseValues))

        // Probability of loss (negative outcome)
        let probLoss = results.probabilityBelow(0)

        let output = """
        Value at Risk (VaR) Analysis:

        VaR at \(confidenceLevel.percent())% Confidence:
        • VaR: \(formatNumber(varValue, decimals: 2))
        • Interpretation: With \(confidenceLevel.percent())% confidence, losses will not exceed \(formatNumber(abs(varValue), decimals: 2))
        • Or: There is a \((1 - confidenceLevel).percent())% chance of losses exceeding \(formatNumber(abs(varValue), decimals: 2))

        Conditional VaR (CVaR / Expected Shortfall):
        • CVaR: \(formatNumber(cvar, decimals: 2))
        • Average loss in worst \((1 - confidenceLevel).percent())% of cases

        Risk Metrics:
        • Probability of Loss (< 0): \(probLoss.percent())%
        • Mean Outcome: \(formatNumber(results.statistics.mean, decimals: 2))
        • Worst Case: \(formatNumber(results.statistics.min, decimals: 2))
        • Best Case: \(formatNumber(results.statistics.max, decimals: 2))

        Percentile Reference:
        • P5 (95% VaR): \(formatNumber(results.percentiles.p5, decimals: 2))
        • P10 (90% VaR): \(formatNumber(results.percentiles.p10, decimals: 2))
        • P25 (75% VaR): \(formatNumber(results.percentiles.p25, decimals: 2))
        • P50 (Median): \(formatNumber(results.percentiles.p50, decimals: 2))

        \(varValue < 0 ? "⚠️  VaR indicates risk of losses" : "✓ VaR is positive - low risk of losses")
        """

        return .success(text: output)
    }
}

// MARK: - 5. Calculate Probability

/// Calculate probabilities from simulation results.
///
/// Exposed to clients as the `calculate_probability` tool.
public struct CalculateProbabilityTool: MCPToolHandler, Sendable {
    /// The `calculate_probability` tool definition: name, description and input schema.
    public let tool = MCPTool(
        name: "calculate_probability",
        description: """
        Calculate probabilities from simulation results.

        Supports three types of probability calculations:
        • above: P(X > threshold) - probability of exceeding a value
        • below: P(X < threshold) - probability below a value
        • between: P(lower < X < upper) - probability within a range

        Example use cases:
        • P(Profit > $500,000) - probability of high profits
        • P(Loss < 0) - probability of loss
        • P($400,000 < Profit < $600,000) - probability of target range

        Returns probability as both decimal (0-1) and percentage (0-100%).
        """,
        inputSchema: MCPToolInputSchema(
            properties: [
                "values": MCPSchemaProperty(
                    type: "array",
                    description: "Simulation outcome values",
                    items: MCPSchemaItems(type: "number")
                ),
                "type": MCPSchemaProperty(
                    type: "string",
                    description: "Type of probability calculation",
                    enum: ["above", "below", "between"]
                ),
                "threshold": MCPSchemaProperty(
                    type: "number",
                    description: "Threshold value (for 'above' or 'below' types)"
                ),
                "lower": MCPSchemaProperty(
                    type: "number",
                    description: "Lower bound (for 'between' type)"
                ),
                "upper": MCPSchemaProperty(
                    type: "number",
                    description: "Upper bound (for 'between' type)"
                )
            ],
            required: ["values", "type"]
        )
    )

    /// Creates the `calculate_probability` handler.
    public init() {}

    /// Runs `calculate_probability` against the caller's arguments.
    /// - Parameter arguments: Values keyed by the input schema's property names.
    /// - Returns: The tool's formatted result.
    /// - Throws: If a required argument is missing or the computation fails.
    public func execute(arguments: [String: AnyCodable]?) async throws -> MCPToolCallResult {
        guard let args = arguments else {
            throw ToolError.invalidArguments("Missing arguments")
        }

        let values = try args.getDoubleArray("values")
        let probType = try args.getString("type")

        guard !values.isEmpty else {
            throw ToolError.invalidArguments("Values array cannot be empty")
        }

        let results = SimulationResults(values: values)
        var probability: Double
        var description: String

        switch probType {
        // Each branch needs a different argument, so none of them can be unconditionally
        // required. Reading optionally lets the error name the branch that needs the key.
        case "above":
            guard let threshold = args.getDoubleOptional("threshold") else {
                throw ToolError.invalidArguments("Probability type 'above' requires 'threshold'")
            }
            probability = results.probabilityAbove(threshold)
            description = "P(X > \(formatNumber(threshold, decimals: 2)))"

        case "below":
            guard let threshold = args.getDoubleOptional("threshold") else {
                throw ToolError.invalidArguments("Probability type 'below' requires 'threshold'")
            }
            probability = results.probabilityBelow(threshold)
            description = "P(X < \(formatNumber(threshold, decimals: 2)))"

        case "between":
            guard let lower = args.getDoubleOptional("lower"),
                  let upper = args.getDoubleOptional("upper") else {
                throw ToolError.invalidArguments("Probability type 'between' requires 'lower' and 'upper'")
            }
            probability = results.probabilityBetween(lower, upper)
            description = "P(\(formatNumber(lower, decimals: 2)) < X < \(formatNumber(upper, decimals: 2)))"

        default:
            throw ToolError.invalidArguments("Invalid probability type. Use 'above', 'below', or 'between'")
        }

        // Interpret probability
        let interpretation = probability > 0.75 ? "Very likely" :
                            probability > 0.50 ? "Likely" :
                            probability > 0.25 ? "Possible" :
                            probability > 0.10 ? "Unlikely" : "Very unlikely"

        let output = """
        Probability Calculation:

        Query: \(description)

        Result:
        • Probability: \(formatNumber(probability, decimals: 4)) (\(probability.percent())%)
        • Interpretation: \(interpretation)
        • Sample Size: \(formatNumber(Double(values.count), decimals: 0)) iterations

        Context:
        • Mean: \(formatNumber(results.statistics.mean, decimals: 2))
        • Median: \(formatNumber(results.statistics.median, decimals: 2))
        • Std Dev: \(formatNumber(results.statistics.stdDev, decimals: 2))

        Confidence:
        With \(values.count) simulations, the probability estimate has:
        • Standard error: ±\(sqrt(probability * (1 - probability) / Double(values.count)).percent())%
        """

        return .success(text: output)
    }
}

// MARK: - 6. Sensitivity Analysis

/// Perform single-variable sensitivity analysis.
///
/// Exposed to clients as the `sensitivity_analysis` tool.
public struct SensitivityAnalysisTool: MCPToolHandler, Sendable {
    /// The `sensitivity_analysis` tool definition: name, description and input schema.
    public let tool = MCPTool(
        name: "sensitivity_analysis",
        description: """
        Perform single-variable sensitivity analysis.

        Tests how changes in one input variable affect the outcome by:
        1. Varying the input across a range (e.g., ±20%)
        2. Recalculating the outcome at each level
        3. Measuring the change in outcome

        Helps identify which variables have the most impact on results.

        REQUIRED STRUCTURE (Percent Change):
        {
          "baseValue": 1000000,
          "variableRange": {"percentChange": 20},
          "calculation": "{0} * 0.4",
          "variableName": "Revenue"
        }

        REQUIRED STRUCTURE (Explicit Range):
        {
          "baseValue": 1000000,
          "variableRange": {"min": 800000, "max": 1200000},
          "calculation": "{0} - 600000",
          "variableName": "Revenue"
        }

        Example: Test profit sensitivity to revenue changes (±30%)
        {
          "baseValue": 1000000,
          "variableRange": {"percentChange": 30},
          "calculation": "{0} - 600000",
          "variableName": "Revenue",
          "steps": 15
        }

        Returns sensitivity metrics and input-output table showing impact.
        """,
        inputSchema: MCPToolInputSchema(
            properties: [
                "baseValue": MCPSchemaProperty(
                    type: "number",
                    description: "Base (current) value of the input variable"
                ),
                "variableRange": MCPSchemaProperty(
                    type: "object",
                    description: """
                    Range to test the variable. Use ONE of:
                    • {"percentChange": 20} - test ±20% from base value
                    • {"min": 80, "max": 120} - test explicit min/max range

                    Examples:
                    - {"percentChange": 25} tests 75% to 125% of base
                    - {"min": 500000, "max": 1500000} tests explicit range
                    """
                ),
                "calculation": MCPSchemaProperty(
                    type: "string",
                    description: """
                    Formula using {0} or x to reference the variable. Example: "{0} * 1.2 - 50000"

                    \(CallerFormula.syntaxSummary)
                    """
                ),
                "steps": MCPSchemaProperty(
                    type: "number",
                    description: "Number of test points (default: 11). More steps = smoother analysis."
                ),
                "variableName": MCPSchemaProperty(
                    type: "string",
                    description: "Name of the variable being tested (optional, for display)"
                )
            ],
            required: ["baseValue", "variableRange", "calculation"]
        )
    )

    /// Creates the `sensitivity_analysis` handler.
    public init() {}

    /// Runs `sensitivity_analysis` against the caller's arguments.
    /// - Parameter arguments: Values keyed by the input schema's property names.
    /// - Returns: The tool's formatted result.
    /// - Throws: If a required argument is missing or the computation fails.
    public func execute(arguments: [String: AnyCodable]?) async throws -> MCPToolCallResult {
        guard let args = arguments else {
            throw ToolError.invalidArguments("Missing arguments")
        }

        let baseValue = try args.getDouble("baseValue")
        let calculation = try args.getString("calculation")
        let steps = args.getIntOptional("steps") ?? 11
        let variableName = args.getStringOptional("variableName") ?? "Variable"

        guard let rangeDict = args["variableRange"]?.value as? [String: AnyCodable] else {
            throw ToolError.invalidArguments("Missing or invalid 'variableRange'")
        }

        // Helper to extract Double from AnyCodable (handles both Double and Int)
        func getRangeParam(_ key: String) -> Double? {
            if let d = rangeDict[key]?.value as? Double { return d }
            if let i = rangeDict[key]?.value as? Int { return Double(i) }
            return nil
        }

        // Determine range
        let minValue: Double
        let maxValue: Double

        if let percentChange = getRangeParam("percentChange") {
            let delta = baseValue * (percentChange / 100.0)
            minValue = baseValue - delta
            maxValue = baseValue + delta
        } else if let min = getRangeParam("min"),
                  let max = getRangeParam("max") {
            minValue = min
            maxValue = max
        } else {
            throw ToolError.invalidArguments("variableRange must specify either 'percentChange' or 'min' and 'max'")
        }

        // Generate test values
        let stepDivisor = Double(steps - 1)
        guard stepDivisor > 0 else {
            throw ToolError.invalidArguments("At least two steps are required to sweep a range")
        }
        let stepSize = (maxValue - minValue) / stepDivisor
        var results: [(input: Double, output: Double)] = []

        // Check the formula before sweeping it; a point where it has no value fails the sweep.
        let formula = try CallerFormula(calculation, argument: "calculation", names: ["x"])

        for i in 0..<steps {
            let inputValue = minValue + Double(i) * stepSize
            let outputValue = try formula.value(at: [inputValue])
            results.append((input: inputValue, output: outputValue))
        }

        // Calculate base output
        let baseOutput = try formula.value(at: [baseValue])

        // Calculate sensitivity metrics
        // `results` is built from the trial loop; an empty run would have trapped here.
        let outputs = results.map { $0.output }
        guard let maxOutput = outputs.max(), let minOutput = outputs.min() else {
            throw ToolError.invalidArguments("Sensitivity analysis produced no results")
        }
        let outputRange = maxOutput - minOutput
        let inputRange = maxValue - minValue
        let sensitivity = outputRange / inputRange

        var output = """
        Sensitivity Analysis: \(variableName)

        Base Case:
        • Input: \(formatNumber(baseValue, decimals: 2))
        • Output: \(formatNumber(baseOutput, decimals: 2))

        Range Tested:
        • Min Input: \(formatNumber(minValue, decimals: 2))
        • Max Input: \(formatNumber(maxValue, decimals: 2))
        • Input Range: \(formatNumber(inputRange, decimals: 2))

        Output Response:
        • Min Output: \(formatNumber(minOutput, decimals: 2))
        • Max Output: \(formatNumber(maxOutput, decimals: 2))
        • Output Range: \(formatNumber(outputRange, decimals: 2))

        Sensitivity:
        • Sensitivity Factor: \(formatNumber(sensitivity, decimals: 4))
        • Interpretation: 1 unit change in input → \(formatNumber(sensitivity, decimals: 2)) unit change in output

        Input-Output Table:
        """

        for result in results {
            let marker = abs(result.input - baseValue) < stepSize * 0.1 ? " ← Base" : ""
            output += "\n  \(formatNumber(result.input, decimals: 2)) → \(formatNumber(result.output, decimals: 2))\(marker)"
        }

        return .success(text: output)
    }
}

// MARK: - 7. Tornado Analysis

/// Perform tornado (sensitivity) analysis across multiple variables.
///
/// Exposed to clients as the `tornado_analysis` tool.
public struct TornadoAnalysisTool: MCPToolHandler, Sendable {
    /// The `tornado_analysis` tool definition: name, description and input schema.
    public let tool = MCPTool(
        name: "tornado_analysis",
        description: """
        Perform tornado (sensitivity) analysis across multiple variables.

        Tests each input variable independently by varying it while holding
        others constant, then ranks variables by their impact on the outcome.

        Creates a "tornado diagram" (visualized as text) showing which
        variables have the most influence on results.

        REQUIRED STRUCTURE:
        {
          "variables": [
            {"name": "Revenue", "baseValue": 1000000, "lowValue": 800000, "highValue": 1200000},
            {"name": "Costs", "baseValue": 600000, "lowValue": 500000, "highValue": 700000}
          ],
          "calculation": "{0} - {1}"
        }

        Example: Identify key profit drivers
        {
          "variables": [
            {"name": "Revenue", "baseValue": 1000000, "lowValue": 900000, "highValue": 1100000},
            {"name": "Operating Costs", "baseValue": 600000, "lowValue": 550000, "highValue": 650000},
            {"name": "Marketing Costs", "baseValue": 100000, "lowValue": 80000, "highValue": 120000}
          ],
          "calculation": "{0} - {1} - {2}"
        }

        Example: Project NPV sensitivity
        {
          "variables": [
            {"name": "Initial Investment", "baseValue": 500000, "lowValue": 450000, "highValue": 600000},
            {"name": "Annual Cash Flow", "baseValue": 150000, "lowValue": 120000, "highValue": 180000},
            {"name": "Discount Rate", "baseValue": 0.1, "lowValue": 0.08, "highValue": 0.12}
          ],
          "calculation": "{1} / {2} - {0}"
        }

        Returns ranked list showing which variables have the greatest impact.
        """,
        inputSchema: MCPToolInputSchema(
            properties: [
                "variables": MCPSchemaProperty(
                    type: "array",
                    description: """
                    Array of variables to test. Each object must have:
                    • name (string): Variable name for display
                    • baseValue (number): Expected/current value
                    • lowValue (number): Pessimistic scenario value
                    • highValue (number): Optimistic scenario value

                    Example: [{"name": "Revenue", "baseValue": 1000000, "lowValue": 800000, "highValue": 1200000}]
                    """,
                    items: MCPSchemaItems(type: "object")
                ),
                "calculation": MCPSchemaProperty(
                    type: "string",
                    description: """
                    Formula using {0}, {1}, {2}, etc. to reference variables in order. Example: "{0} - {1} - {2}" for Revenue - Cost1 - Cost2
                    A variable whose name is an identifier (letters, digits and underscores, not
                    starting with a digit) can also be written by name: "revenue - cost1 - cost2".

                    \(CallerFormula.syntaxSummary)
                    """
                )
            ],
            required: ["variables", "calculation"]
        )
    )

    /// Creates the `tornado_analysis` handler.
    public init() {}

    /// Runs `tornado_analysis` against the caller's arguments.
    /// - Parameter arguments: Values keyed by the input schema's property names.
    /// - Returns: The tool's formatted result.
    /// - Throws: If a required argument is missing or the computation fails.
    public func execute(arguments: [String: AnyCodable]?) async throws -> MCPToolCallResult {
        guard let args = arguments else {
            throw ToolError.invalidArguments("Missing arguments")
        }

        guard let variablesAnyCodable = args["variables"]?.value as? [AnyCodable] else {
            throw ToolError.invalidArguments("Missing or invalid 'variables' array")
        }

        let calculation = try args.getString("calculation")

        // Parse variables
        struct Variable {
            let name: String
            let baseValue: Double
            let lowValue: Double
            let highValue: Double
        }

        // Helper to extract Double from AnyCodable (handles both Double and Int)
        func getVarParam(_ dict: [String: AnyCodable], _ key: String) -> Double? {
            if let d = dict[key]?.value as? Double { return d }
            if let i = dict[key]?.value as? Int { return Double(i) }
            return nil
        }

        var variables: [Variable] = []
        for varItem in variablesAnyCodable {
            guard let varDict = varItem.value as? [String: AnyCodable] else {
                throw ToolError.invalidArguments("Each variable must be an object")
            }
            guard let name = varDict["name"]?.value as? String,
                  let base = getVarParam(varDict, "baseValue"),
                  let low = getVarParam(varDict, "lowValue"),
                  let high = getVarParam(varDict, "highValue") else {
                throw ToolError.invalidArguments("Each variable must have 'name', 'baseValue', 'lowValue', and 'highValue'")
            }
            variables.append(Variable(name: name, baseValue: base, lowValue: low, highValue: high))
        }

        guard !variables.isEmpty else {
            throw ToolError.invalidArguments("Must provide at least one variable")
        }

        // Calculate base case
        // Check the formula before testing any variable; a point where it has no value fails
        // the analysis.
        let formula = try CallerFormula(
            calculation, argument: "calculation", names: variables.map(\.name))
        let baseInputs = variables.map { $0.baseValue }
        let baseOutput = try formula.value(at: baseInputs)

        // Test each variable
        struct Impact {
            let name: String
            let lowOutput: Double
            let highOutput: Double
            let range: Double
        }

        var impacts: [Impact] = []

        for (index, variable) in variables.enumerated() {
            // Test low value
            var lowInputs = baseInputs
            lowInputs[index] = variable.lowValue
            let lowOutput = try formula.value(at: lowInputs)

            // Test high value
            var highInputs = baseInputs
            highInputs[index] = variable.highValue
            let highOutput = try formula.value(at: highInputs)

            let range = abs(highOutput - lowOutput)
            // Two outputs that are each finite can still differ by more than a Double holds.
            guard range.isFinite else {
                throw ToolError.invalidArguments(
                    "calculation gives outputs for '\(variable.name)' whose difference "
                    + "(high - low) is not a finite number")
            }
            impacts.append(Impact(name: variable.name, lowOutput: lowOutput, highOutput: highOutput, range: range))
        }

        // Sort by impact (range)
        impacts.sort { $0.range > $1.range }

        // Generate output
        var output = """
        Tornado Analysis:

        Base Case Output: \(formatNumber(baseOutput, decimals: 2))

        Variables Ranked by Impact:
        """

        let maxRange = impacts.first?.range ?? 1.0

        for (rank, impact) in impacts.enumerated() {
            // When no variable moves the output at all, the widest range is zero and there
            // is no share to draw: 0 / 0 is NaN, and converting that stopped the process.
            // No impact is drawn as no bar.
            let share = maxRange > 0 ? impact.range / maxRange : 0
            guard share.isFinite, share >= 0, share <= 1 else {
                throw ToolError.invalidArguments(
                    "calculation gives an impact for '\(impact.name)' that cannot be ranked")
            }
            let barLength = Int(share * 30)
            let bar = String(repeating: "█", count: barLength)
            output += """

        \(rank + 1). \(impact.name)
           Low:  \(formatNumber(impact.lowOutput, decimals: 2))  \(bar)
           High: \(formatNumber(impact.highOutput, decimals: 2))
           Range: \(formatNumber(impact.range, decimals: 2)) (\((impact.range / baseOutput).percent())% of base)
        """
        }

        output += """


        Interpretation:
        • Variables at the top have the greatest impact on outcomes
        • Focus risk management and analysis efforts on top-ranked variables
        • Consider fixing or hedging high-impact variables if possible
        """

        return .success(text: output)
    }
}

// MARK: - Helper Functions

// MARK: - 8. Scenario Analysis

/// The `run_scenario_analysis` MCP tool.
///
/// Exposed to clients as the `run_scenario_analysis` tool.
public struct RunScenarioAnalysisTool: MCPToolHandler, Sendable {
    /// The `run_scenario_analysis` tool definition: name, description and input schema.
    public let tool = MCPTool(
        name: "run_scenario_analysis",
        description: """
        Run discrete scenario analysis to compare multiple "what-if" cases.

        Scenario analysis evaluates outcomes under different assumptions:
        • Base Case: Expected/most likely assumptions
        • Best Case: Optimistic assumptions
        • Worst Case: Pessimistic assumptions
        • Custom Cases: Any specific assumption sets

        Each scenario defines fixed values for all inputs, and the model
        calculates outcomes. Results are compared side-by-side.

        REQUIRED STRUCTURE:
        {
          "inputNames": ["Revenue", "Costs"],
          "calculation": "{0} - {1}",
          "scenarios": [
            {"name": "Base Case", "values": [1000000, 700000]},
            {"name": "Best Case", "values": [1200000, 600000]},
            {"name": "Worst Case", "values": [800000, 800000]}
          ],
          "iterations": 1000
        }

        Common Applications:
        • Revenue Planning: Compare conservative/aggressive growth scenarios
        • Project Evaluation: Best/worst/most likely outcomes
        • Strategic Planning: Evaluate different market conditions
        • Risk Assessment: Understand range of possible outcomes
        • Sensitivity Testing: How do key assumptions affect results?

        Examples:

        1. Profit Scenario Analysis:
        {
          "inputNames": ["Revenue", "Variable Costs", "Fixed Costs"],
          "calculation": "{0} - {1} - {2}",
          "scenarios": [
            {"name": "Base Case", "values": [1000000, 400000, 200000]},
            {"name": "High Growth", "values": [1500000, 600000, 200000]},
            {"name": "Recession", "values": [700000, 280000, 200000]}
          ],
          "iterations": 1000
        }

        2. NPV Scenario Analysis:
        {
          "inputNames": ["Initial Investment", "Annual Cash Flow", "Years"],
          "calculation": "{1} * {2} - {0}",
          "scenarios": [
            {"name": "Conservative", "values": [500000, 120000, 5]},
            {"name": "Moderate", "values": [500000, 150000, 7]},
            {"name": "Aggressive", "values": [500000, 180000, 10]}
          ],
          "iterations": 1000
        }

        Returns side-by-side comparison with statistics for each scenario.
        """,
        inputSchema: MCPToolInputSchema(
            properties: [
                "inputNames": MCPSchemaProperty(
                    type: "array",
                    description: "Names of input variables (in order, matching calculation placeholders)",
                    items: MCPSchemaItems(type: "string")
                ),
                "calculation": MCPSchemaProperty(
                    type: "string",
                    description: """
                    Formula using {0}, {1}, {2}, etc. for inputs.
                    Examples:
                    • "{0} - {1}" - Revenue minus Costs
                    • "{0} * (1 - {1})" - Revenue × (1 - Cost Ratio)
                    • "({0} - {1}) / {0}" - Profit Margin
                    An input whose name (from inputNames) is an identifier (letters, digits and
                    underscores, not starting with a digit) can also be written by name:
                    "Revenue - Costs".

                    \(CallerFormula.syntaxSummary)
                    """
                ),
                "scenarios": MCPSchemaProperty(
                    type: "array",
                    description: """
                    Array of scenarios. Each object must have:
                    • name (string): Scenario name (e.g., "Base Case", "Best Case")
                    • values (array of numbers): Values for each input (must match order of inputNames)

                    Example:
                    [
                      {"name": "Base Case", "values": [1000000, 700000]},
                      {"name": "Best Case", "values": [1200000, 600000]}
                    ]
                    """,
                    items: MCPSchemaItems(type: "object")
                ),
                "iterations": MCPSchemaProperty(
                    type: "number",
                    description: "Monte Carlo iterations per scenario (default: 1000). Use 1 for pure deterministic analysis."
                )
            ],
            required: ["inputNames", "calculation", "scenarios"]
        )
    )

    /// Creates the `run_scenario_analysis` handler.
    public init() {}

    /// Runs `run_scenario_analysis` against the caller's arguments.
    /// - Parameter arguments: Values keyed by the input schema's property names.
    /// - Returns: The tool's formatted result.
    /// - Throws: If a required argument is missing or the computation fails.
    public func execute(arguments: [String: AnyCodable]?) async throws -> MCPToolCallResult {
        guard let args = arguments else {
            throw ToolError.invalidArguments("Missing arguments")
        }

        let inputNames = try args.getStringArray("inputNames")
        let calculation = try args.getString("calculation")
        let iterations = args.getIntOptional("iterations") ?? 1000

        // Arguments arrive as an array of `AnyCodable`, each wrapping an object; casting the
        // array straight to `[[String: AnyCodable]]` never matched, so every call was refused.
        guard let scenarioValues = args["scenarios"]?.value as? [AnyCodable] else {
            throw ToolError.invalidArguments("scenarios must be an array of objects")
        }
        var scenariosArray: [[String: AnyCodable]] = []
        for scenarioValue in scenarioValues {
            guard let scenarioDict = scenarioValue.value as? [String: AnyCodable] else {
                throw ToolError.invalidArguments("scenarios must be an array of objects")
            }
            scenariosArray.append(scenarioDict)
        }

        guard !scenariosArray.isEmpty else {
            throw ToolError.invalidArguments("Must provide at least one scenario")
        }

        // Parse scenarios
        struct ScenarioConfig {
            let name: String
            let values: [Double]
        }

        var scenarioConfigs: [ScenarioConfig] = []
        for scenarioDict in scenariosArray {
            guard let name = scenarioDict["name"]?.value as? String else {
                throw ToolError.invalidArguments("Each scenario must have a 'name'")
            }

            guard let valuesArray = scenarioDict["values"]?.value as? [AnyCodable] else {
                throw ToolError.invalidArguments("Each scenario must have a 'values' array")
            }

            var values: [Double] = []
            for value in valuesArray {
                if let doubleVal = value.value as? Double {
                    values.append(doubleVal)
                } else if let intVal = value.value as? Int {
                    values.append(Double(intVal))
                } else {
                    throw ToolError.invalidArguments("All scenario values must be numbers")
                }
            }

            if values.count != inputNames.count {
                throw ToolError.invalidArguments("Scenario '\(name)' has \(values.count) values but \(inputNames.count) inputs are defined")
            }

            scenarioConfigs.append(ScenarioConfig(name: name, values: values))
        }

        // Check the formula before any scenario runs. The model callback cannot throw, so a
        // failure is recorded and the analysis fails with it.
        let formula = try CallerFormula(calculation, argument: "calculation", names: inputNames)
        let model: @Sendable ([Double]) -> Double = { inputs in
            formula.recordedValue(at: inputs)
        }

        var analysis = ScenarioAnalysis(
            inputNames: inputNames,
            model: model,
            iterations: iterations
        )

        // Add each scenario
        for config in scenarioConfigs {
            let scenario = Scenario(name: config.name) { scenarioConfig in
                for (index, inputName) in inputNames.enumerated() {
                    scenarioConfig.setValue(config.values[index], forInput: inputName)
                }
            }
            analysis.addScenario(scenario)
        }

        // Run analysis
        let results: [String: SimulationResults]
        do {
            results = try analysis.run()
        } catch {
            try formula.throwIfFailed()
            throw error
        }
        try formula.throwIfFailed()
        let comparison = ScenarioComparison(results: results)

        // Generate output
        var output = """
        Scenario Analysis Results

        Model:
        • Formula: \(calculation)
        • Inputs: \(inputNames.joined(separator: ", "))
        • Iterations per scenario: \(formatNumber(Double(iterations), decimals: 0))

        """

        // Summary table
        output += "\nScenario Comparison:\n"
        output += "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n"
        output += "Scenario".paddingRight(toLength: 20) + " | Mean      | Median    | Std Dev   | P5        | P95\n"
        output += "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n"

        for config in scenarioConfigs {
            if let scenarioResults = results[config.name] {
                let stats = scenarioResults.statistics
                let percentiles = scenarioResults.percentiles

                output += "\(config.name.paddingRight(toLength: 20)) | "
                output += "\(formatNumber(stats.mean, decimals: 0).paddingLeft(toLength: 9)) | "
                output += "\(formatNumber(stats.median, decimals: 0).paddingLeft(toLength: 9)) | "
                output += "\(formatNumber(stats.stdDev, decimals: 0).paddingLeft(toLength: 9)) | "
                output += "\(formatNumber(percentiles.p5, decimals: 0).paddingLeft(toLength: 9)) | "
                output += "\(formatNumber(percentiles.p95, decimals: 0))\n"
            }
        }

        output += "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n"

        // Best/Worst scenarios
        let bestByMean = comparison.bestScenario(by: .mean)
        let worstByMean = comparison.worstScenario(by: .mean)

        output += """


        Key Insights:
        • Best Scenario (by mean): \(bestByMean.name) - \(formatNumber(bestByMean.results.statistics.mean, decimals: 2))
        • Worst Scenario (by mean): \(worstByMean.name) - \(formatNumber(worstByMean.results.statistics.mean, decimals: 2))
        • Range: \(formatNumber(bestByMean.results.statistics.mean - worstByMean.results.statistics.mean, decimals: 2))

        Input Assumptions by Scenario:
        """

        for (scenarioIndex, config) in scenarioConfigs.enumerated() {
            output += "\n\n\(scenarioIndex + 1). \(config.name):"
            for (inputIndex, inputName) in inputNames.enumerated() {
                output += "\n   • \(inputName): \(formatNumber(config.values[inputIndex], decimals: 2))"
            }
        }

        output += """


        Interpretation:
        • Each scenario uses fixed assumptions for inputs
        • Compare outcomes to understand impact of different assumptions
        • Best/worst cases show potential range of outcomes
        • Use scenario planning for strategic decision-making

        Next Steps:
        • Identify which scenarios are most likely
        • Develop contingency plans for worst-case scenarios
        • Understand key drivers that distinguish scenarios
        """

        return .success(text: output)
    }
}
