<div align="center">

<h1>cache</h1>

<a href="https://github.com/Tape-Out/xrspec"><img alt="spec" src="https://img.shields.io/badge/spec-v0.3-2E3440?style=flat-square"></a>
<img alt="lang" src="https://img.shields.io/badge/lang-BSV-4C6A92?style=flat-square">
<img alt="bus" src="https://img.shields.io/badge/bus-flat-5E81AC?style=flat-square">
<a href="LICENSE-MIT"><img alt="MIT" src="https://img.shields.io/badge/MIT-5E81AC?style=flat-square"></a>
<a href="LICENSE-APACHE"><img alt="Apache-2.0" src="https://img.shields.io/badge/Apache--2.0-6D8CB5?style=flat-square"></a>
<a href="LICENSE-MULAN"><img alt="MulanPSL-2.0" src="https://img.shields.io/badge/MulanPSL--2.0-8FC6D6?style=flat-square"></a>

<sub>A first level cache between a core and the fabric: direct mapped, write through, allocate on read.</sub>

</div>

<hr>

<h3>Configuration</h3>

<div align="center">
<table>
<tr><th align="center" valign="middle"><small>Knob</small></th><th align="center" valign="middle"><small>Default</small></th><th align="center" valign="middle"><small>Type / Domain</small></th><th align="center" valign="middle"><small>Description</small></th></tr>
<tr><td align="center" valign="middle"><small><code>cachedBit</code></small></td><td align="center" valign="middle"><small><code>31</code></small></td><td align="center" valign="middle"><small><code>[0, 31]</code></small></td><td align="center" valign="middle"><small>Parameter cachedBit</small></td></tr>
<tr><td align="center" valign="middle"><small><code>lines</code></small></td><td align="center" valign="middle"><small><code>8</code></small></td><td align="center" valign="middle"><small><code>[1, 256]</code></small></td><td align="center" valign="middle"><small>Parameter lines</small></td></tr>
<tr><td align="center" valign="middle"><small><code>wpl</code></small></td><td align="center" valign="middle"><small><code>4</code></small></td><td align="center" valign="middle"><small><code>[1, 16]</code></small></td><td align="center" valign="middle"><small>Parameter wpl</small></td></tr>
<tr><td align="center" valign="middle"><small><code>ways</code></small></td><td align="center" valign="middle"><small><code>1</code></small></td><td align="center" valign="middle"><small><code>[1, 2, 4]</code></small></td><td align="center" valign="middle"><small>Parameter ways</small></td></tr>
<tr><td align="center" valign="middle"><small><code>stats</code></small></td><td align="center" valign="middle"><small><code>True</code></small></td><td align="center" valign="middle"><small><code>bool</code></small></td><td align="center" valign="middle"><small>Feature toggle stats</small></td></tr>
<tr><td align="center" valign="middle"><small><code>writeBack</code></small></td><td align="center" valign="middle"><small><code>False</code></small></td><td align="center" valign="middle"><small><code>bool</code></small></td><td align="center" valign="middle"><small>Feature toggle writeBack</small></td></tr>
<tr><td align="center" valign="middle"><small><code>ecc</code></small></td><td align="center" valign="middle"><small><code>False</code></small></td><td align="center" valign="middle"><small><code>bool</code></small></td><td align="center" valign="middle"><small>Feature toggle ecc</small></td></tr>
<tr><td align="center" valign="middle"><small><code>zicbom</code></small></td><td align="center" valign="middle"><small><code>False</code></small></td><td align="center" valign="middle"><small><code>bool</code></small></td><td align="center" valign="middle"><small>Feature toggle zicbom</small></td></tr>
</table>
</div>

<details>
<summary><sub>Register Map</sub></summary>

<br />

<div align="center">
<table>
<tr><th align="center" valign="middle"><small>Offset</small></th><th align="center" valign="middle"><small>Register</small></th><th align="center" valign="middle"><small>Description</small></th></tr>
<tr><td align="center" valign="middle"><small><code>0x000</code></small></td><td align="center" valign="middle"><small><code>hits</code></small></td><td align="center" valign="middle"><small>read hits since reset</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x004</code></small></td><td align="center" valign="middle"><small><code>misses</code></small></td><td align="center" valign="middle"><small>read misses since reset</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x008</code></small></td><td align="center" valign="middle"><small><code>geom</code></small></td><td align="center" valign="middle"><small>lines and words per line, tied off at assembly time</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x00C</code></small></td><td align="center" valign="middle"><small><code>cfg</code></small></td><td align="center" valign="middle"><small>associativity ways and write-back capability</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x010</code></small></td><td align="center" valign="middle"><small><code>ctrl</code></small></td><td align="center" valign="middle"><small>cache maintenance control</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x014</code></small></td><td align="center" valign="middle"><small><code>cbo_addr</code></small></td><td align="center" valign="middle"><small>target address for Zicbom cache line maintenance</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x018</code></small></td><td align="center" valign="middle"><small><code>cbo_cmd</code></small></td><td align="center" valign="middle"><small>Zicbom command (0=inval, 1=clean, 2=flush)</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x01C</code></small></td><td align="center" valign="middle"><small><code>ecc_sts</code></small></td><td align="center" valign="middle"><small>Hsiao ECC correctable and uncorrectable error counts</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x020</code></small></td><td align="center" valign="middle"><small><code>ecc_inj</code></small></td><td align="center" valign="middle"><small>ECC error injection mask (bit 0 single-bit, bit 1 double-bit)</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x0F4</code></small></td><td align="center" valign="middle"><small><code>arch_id</code></small></td><td align="center" valign="middle"><small>architecture identifier</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x0F8</code></small></td><td align="center" valign="middle"><small><code>cap</code></small></td><td align="center" valign="middle"><small>hardware capability mask</small></td></tr>
<tr><td align="center" valign="middle"><small><code>0x0FC</code></small></td><td align="center" valign="middle"><small><code>version</code></small></td><td align="center" valign="middle"><small>IP version</small></td></tr>
</table>
</div>

</details>

<hr>

<h3>Usage</h3>

```console
$ ran lint cache
$ ran test cache
$ ran export cache -f rdl
```

<hr>

<h3>License</h3>

Licensed under [MIT](LICENSE-MIT), [Apache-2.0](LICENSE-APACHE), or [MulanPSL-2.0](LICENSE-MULAN).
