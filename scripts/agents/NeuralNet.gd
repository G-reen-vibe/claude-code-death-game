class_name NeuralNet
extends RefCounted
## A small dense network with hand-written forward and backward passes.
##
## Two heads share one trunk:
##   * the policy head biases the basal algorithm's action scores, and is
##     trained by REINFORCE (log-policy gradient scaled by advantage);
##   * the gene head predicts how the agent's basal parameters should be
##     nudged for the situation it is in, and is trained by regression onto
##     whatever the evolutionary-strategy update decided those parameters
##     should have been.
##
## Everything is float32 packed arrays: an agent's brain is a few kilobytes and
## a hundred of them run at four decisions a second without trouble.

var layer_sizes: Array[int] = []
var weights: Array = []   ## Array[PackedFloat32Array], row-major [out][in]
var biases: Array = []    ## Array[PackedFloat32Array]

var policy_outputs: int = 0
var gene_outputs: int = 0

## Forward-pass scratch, reused by backward().
var _activations: Array = []
var _updates: int = 0


func _init(input_size: int = 1, hidden_a: int = 8, hidden_b: int = 8,
		n_policy: int = 1, n_gene: int = 1, stream: RandomStream = null) -> void:
	policy_outputs = n_policy
	gene_outputs = n_gene
	var out_size: int = n_policy + n_gene
	layer_sizes = [input_size, hidden_a, hidden_b, out_size]
	var rng: RandomStream = stream if stream != null else RandomStream.new(1)
	for l in range(layer_sizes.size() - 1):
		var fan_in: int = layer_sizes[l]
		var fan_out: int = layer_sizes[l + 1]
		var w := PackedFloat32Array()
		w.resize(fan_in * fan_out)
		var b := PackedFloat32Array()
		b.resize(fan_out)
		# Xavier for the trunk; the output layer starts near zero so a fresh
		# agent behaves exactly like the basal algorithm until it learns.
		var is_output: bool = l == layer_sizes.size() - 2
		var scale: float = Cfg.nn_output_init if is_output else sqrt(2.0 / float(fan_in + fan_out))
		for i in w.size():
			w[i] = rng.gauss() * scale
		for i in b.size():
			b[i] = 0.0
		weights.append(w)
		biases.append(b)


func input_size() -> int:
	return layer_sizes[0]


func output_size() -> int:
	return layer_sizes[layer_sizes.size() - 1]


## Forward pass. Hidden layers are tanh, the output layer is linear.
func forward(x: PackedFloat32Array) -> PackedFloat32Array:
	_activations = [x]
	var current: PackedFloat32Array = x
	for l in range(weights.size()):
		var fan_in: int = layer_sizes[l]
		var fan_out: int = layer_sizes[l + 1]
		var w: PackedFloat32Array = weights[l]
		var b: PackedFloat32Array = biases[l]
		var next := PackedFloat32Array()
		next.resize(fan_out)
		var is_output: bool = l == weights.size() - 1
		for o in fan_out:
			var sum: float = b[o]
			var base: int = o * fan_in
			for i in fan_in:
				sum += w[base + i] * current[i]
			next[o] = sum if is_output else tanh(sum)
		_activations.append(next)
		current = next
	return current


## Backpropagate `grad_out` (dLoss/dOutput, already sign-corrected for ascent)
## and apply an SGD step. Assumes forward() ran on the same input.
func backward(grad_out: PackedFloat32Array, lr: float) -> void:
	if _activations.size() != weights.size() + 1:
		return
	var grad: PackedFloat32Array = grad_out
	for l in range(weights.size() - 1, -1, -1):
		var fan_in: int = layer_sizes[l]
		var fan_out: int = layer_sizes[l + 1]
		var w: PackedFloat32Array = weights[l]
		var b: PackedFloat32Array = biases[l]
		var prev: PackedFloat32Array = _activations[l]
		var grad_prev := PackedFloat32Array()
		grad_prev.resize(fan_in)
		for o in fan_out:
			var g: float = grad[o]
			if absf(g) < 1e-9:
				continue
			var base: int = o * fan_in
			for i in fan_in:
				grad_prev[i] += w[base + i] * g
				w[base + i] += lr * g * prev[i]
			b[o] += lr * g
		weights[l] = w
		biases[l] = b
		if l > 0:
			# d/dz of tanh, using the stored activation a = tanh(z).
			var a: PackedFloat32Array = _activations[l]
			for i in fan_in:
				grad_prev[i] *= (1.0 - a[i] * a[i])
		grad = grad_prev
	_updates += 1


## One REINFORCE step: raise the log-probability of `action` in proportion to
## `advantage`, using the softmax over the policy head only.
func policy_step(x: PackedFloat32Array, action: int, advantage: float,
		lr: float, temperature: float = 1.0) -> void:
	if action < 0 or action >= policy_outputs or absf(advantage) < 1e-6:
		return
	var out: PackedFloat32Array = forward(x)
	var logits := PackedFloat32Array()
	logits.resize(policy_outputs)
	var top: float = -1e30
	for i in policy_outputs:
		logits[i] = out[i] / maxf(0.05, temperature)
		top = maxf(top, logits[i])
	var sum: float = 0.0
	for i in policy_outputs:
		logits[i] = exp(logits[i] - top)
		sum += logits[i]
	var grad := PackedFloat32Array()
	grad.resize(output_size())
	for i in policy_outputs:
		var prob: float = logits[i] / maxf(1e-9, sum)
		var onehot: float = 1.0 if i == action else 0.0
		grad[i] = (onehot - prob) * advantage
	backward(grad, lr)


## Regress the gene head towards `target` (a delta per gene) with MSE.
func gene_step(x: PackedFloat32Array, target: PackedFloat32Array, lr: float) -> void:
	if target.size() != gene_outputs:
		return
	var out: PackedFloat32Array = forward(x)
	var grad := PackedFloat32Array()
	grad.resize(output_size())
	for g in gene_outputs:
		var idx: int = policy_outputs + g
		grad[idx] = (target[g] - out[idx])
	backward(grad, lr)


func updates() -> int:
	return _updates


## Mean absolute weight, a cheap readout of how far the network has moved from
## its near-zero initialisation. The UI graphs this per agent.
func weight_magnitude() -> float:
	var total: float = 0.0
	var count: int = 0
	for w in weights:
		for v in w:
			total += absf(v)
			count += 1
	return total / maxf(1.0, float(count))


## How strongly the output layer is currently overriding the basal algorithm.
func output_influence() -> float:
	var w: PackedFloat32Array = weights[weights.size() - 1]
	var total: float = 0.0
	for v in w:
		total += absf(v)
	return total / maxf(1.0, float(w.size()))


func to_dict() -> Dictionary:
	return {
		"layers": layer_sizes,
		"policy_outputs": policy_outputs,
		"gene_outputs": gene_outputs,
		"updates": _updates,
		"weight_magnitude": snappedf(weight_magnitude(), 0.00001),
		"output_influence": snappedf(output_influence(), 0.00001),
	}


## Deep copy, used when a brain is inherited or cloned for analysis.
func duplicate_net() -> NeuralNet:
	var n := NeuralNet.new(1, 1, 1, 1, 1, null)
	n.layer_sizes = layer_sizes.duplicate()
	n.policy_outputs = policy_outputs
	n.gene_outputs = gene_outputs
	n.weights = []
	n.biases = []
	for w in weights:
		n.weights.append((w as PackedFloat32Array).duplicate())
	for b in biases:
		n.biases.append((b as PackedFloat32Array).duplicate())
	n._updates = _updates
	return n
